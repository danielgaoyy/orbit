import AppKit
import AVFoundation
import AVKit
import Foundation
import OrbitAppleLogic
import PDFKit
import SwiftUI

// MARK: - Isolated Leaf Menu View (Prevents Cursor Keystroke Subscription on `OrbitMacCodeEditorView.body`)

private struct OrbitCodeEditorMoreMenuView: View {
    let cursorState: OrbitCodeEditorCursorState
    let documentBox: OrbitCodeEditorDocumentBox
    let modality: OrbitFileViewerModality
    let detectedLineEnding: OrbitLineEnding
    let fileSizeBytes: UInt64?
    let normalizedRelPath: String
    let isFileInGitDiff: Bool
    let isCodeCanvasVisible: Bool
    let supportsTextEditing: Bool
    let isCurrentBufferEditable: Bool
    let isMarkdownSplit: Bool
    let wordWrap: Bool
    let diagnosticsCount: Int
    let showRevealInFinder: Bool
    let palette: OrbitPalette
    let onFind: () -> Void
    let onGoToLine: () -> Void
    let onSymbolOutline: () -> Void
    let onToggleMarkdownSplit: () -> Void
    let onToggleWordWrap: () -> Void
    let onOpenGitDiff: () -> Void
    let onInlineAiEdit: () -> Void
    let onLspHover: (Int, Int) -> Void
    let onLspDefinition: (Int, Int) -> Void
    let onLspReferences: (Int, Int) -> Void
    let onLspCodeActions: (Int, Int) -> Void
    let onLspCompletions: (Int, Int) -> Void
    let onLspRename: (Int, Int) -> Void
    let onLspFormat: () -> Void
    let onOpenDiagnostics: () -> Void
    let onOpenLspServers: () -> Void
    let onOpenFimSettings: () -> Void
    let onAskSideQuestion: () -> Void
    let onCopyRelativePath: () -> Void
    let onCopyFileContent: () -> Void
    let onSaveAs: () -> Void
    let onOpenExternally: () -> Void
    let onRevealInFinder: () -> Void
    let onReload: () -> Void

    var body: some View {
        Menu {
            if modality == .code || modality == .markdown || modality == .ansiLog {
                Section(
                    "Ln \(cursorState.line), Col \(cursorState.column) · \(detectedLineEnding.rawValue) · \(OrbitCodeEditorLogic.formatByteCount(fileSizeBytes ?? UInt64(documentBox.text.utf8.count)))"
                ) {
                    Button(action: onFind) {
                        Label(OrbitL10n.tr("Find in File… (⌘F)"), systemImage: "magnifyingglass")
                    }
                    Button(action: onGoToLine) {
                        Label(OrbitL10n.tr("Go to Line… (⌃G)"), systemImage: "arrow.right.to.line")
                    }
                    if modality == .code || modality == .markdown {
                        Button(action: onSymbolOutline) {
                            Label(OrbitL10n.tr("Document Symbols… (⌘⇧O)"), systemImage: "list.bullet.indent")
                        }
                    }
                    if modality == .markdown {
                        Button(action: onToggleMarkdownSplit) {
                            Label(
                                isMarkdownSplit
                                    ? OrbitL10n.tr("Exit Split Preview")
                                    : OrbitL10n.tr("Side-by-Side Markdown Split"),
                                systemImage: "rectangle.split.2x1"
                            )
                        }
                    }
                    Button(action: onToggleWordWrap) {
                        Label(
                            wordWrap ? OrbitL10n.tr("Disable Word Wrap") : OrbitL10n.tr("Enable Word Wrap"),
                            systemImage: wordWrap ? "checkmark.circle" : "text.word.spacing"
                        )
                    }
                }
            }

            if isFileInGitDiff {
                Button(action: onOpenGitDiff) {
                    Label(OrbitL10n.tr("View Git Diff"), systemImage: "arrow.left.arrow.right")
                }
            }

            if isCodeCanvasVisible {
                Divider()
                if supportsTextEditing {
                    Button(action: onInlineAiEdit) {
                        Label(OrbitL10n.tr("Inline AI Edit… (⌘⇧E)"), systemImage: "sparkles")
                    }
                }

                Menu(OrbitL10n.tr("Language Server (LSP)")) {
                    Button { onLspHover(cursorState.line, cursorState.column) } label: {
                        Label(OrbitL10n.tr("Hover Documentation (⌘I)"), systemImage: "info.circle")
                    }
                    Button { onLspDefinition(cursorState.line, cursorState.column) } label: {
                        Label(OrbitL10n.tr("Go to Definition (F12)"), systemImage: "arrow.turn.down.right")
                    }
                    Button { onLspReferences(cursorState.line, cursorState.column) } label: {
                        Label(OrbitL10n.tr("Find References (⇧F12)"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    if isCurrentBufferEditable {
                        Button { onLspCodeActions(cursorState.line, cursorState.column) } label: {
                            Label(OrbitL10n.tr("Quick Fix / Refactor… (⌘.)"), systemImage: "lightbulb")
                        }
                        Button { onLspCompletions(cursorState.line, cursorState.column) } label: {
                            Label(OrbitL10n.tr("Code Completions (⌃Space)"), systemImage: "text.badge.star")
                        }
                        Button { onLspRename(cursorState.line, cursorState.column) } label: {
                            Label(OrbitL10n.tr("Rename Symbol… (F2)"), systemImage: "pencil.line")
                        }
                        Button(action: onLspFormat) {
                            Label(OrbitL10n.tr("Format Document (⇧⌥F)"), systemImage: "text.alignleft")
                        }
                    }
                    Divider()
                    Button(action: onOpenDiagnostics) {
                        Label(
                            diagnosticsCount == 0
                                ? OrbitL10n.tr("Check Diagnostics")
                                : OrbitL10n.fmt("Diagnostics (%d)", diagnosticsCount),
                            systemImage: "stethoscope"
                        )
                    }
                    Button(action: onOpenLspServers) {
                        Label(OrbitL10n.tr("LSP Server Status…"), systemImage: "server.rack")
                    }
                }

                Button(action: onOpenFimSettings) {
                    Label(OrbitL10n.tr("FIM Autocomplete Settings…"), systemImage: "wand.and.stars")
                }
            }

            Divider()

            Button(action: onAskSideQuestion) {
                Label(
                    cursorState.selectedCharCount > 0
                        ? OrbitL10n.tr("Ask /btw About Selection")
                        : OrbitL10n.tr("Ask /btw About File"),
                    systemImage: "bubble.left.and.text.bubble.right"
                )
            }

            Button(action: onCopyRelativePath) {
                Label(OrbitL10n.tr("Copy Relative Path"), systemImage: "doc.on.doc")
            }

            if modality == .code || modality == .markdown || modality == .ansiLog {
                Button(action: onCopyFileContent) {
                    Label(OrbitL10n.tr("Copy File Content"), systemImage: "doc.on.clipboard")
                }
            }

            Divider()

            Button(action: onSaveAs) {
                Label(OrbitL10n.tr("Save As…"), systemImage: "square.and.arrow.down.on.square")
            }

            Button(action: onOpenExternally) {
                Label(OrbitL10n.tr("Open in External Editor"), systemImage: "arrow.up.right.square")
            }

            if showRevealInFinder {
                Button(action: onRevealInFinder) {
                    Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "folder")
                }
            }

            Divider()

            Button(action: onReload) {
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
}

// MARK: - Header, Breadcrumbs, Truncation Banner & Multi-Modality Media Viewports

extension OrbitMacCodeEditorView {

    // MARK: - Single Crisp 36pt Quiet Header (`OrbitInspectorPaneHeader`)

    @ViewBuilder
    func editorHeader(
        file: FfiWorkspaceFile?,
        modality: OrbitFileViewerModality,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(forPath: normalizedRelPath, isDirectory: false)
        let isWritableComplete = file?.writable == true && file?.truncated == false
        let supportsTextEditing = (modality == .code || modality == .markdown || modality == .ansiLog) && isWritableComplete
        let showRevealInFinder = scope.isLocalHost
            && OrbitInspectorTabScopeContext.localFilesystemPath(for: path, tab: tab, store: store) != nil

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
                .fixedSize()
                .help(OrbitL10n.tr("Toggle LSP Diagnostics"))
            }

            Spacer(minLength: 4)

            if file != nil && (modality == .markdown || modality == .ansiLog || modality == .code) {
                modeToggleControl(
                    modality: modality,
                    writable: isWritableComplete,
                    palette: palette
                )
                .fixedSize()
            }

            if supportsTextEditing && isDirty {
                Button {
                    saveFile(forceOverwrite: false)
                } label: {
                    Text(isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(palette.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(isSaving)
                .help(OrbitL10n.tr("Save (⌘S)"))
            }

            OrbitCodeEditorMoreMenuView(
                cursorState: cursorState,
                documentBox: documentBox,
                modality: modality,
                detectedLineEnding: detectedLineEnding,
                fileSizeBytes: file?.sizeBytes,
                normalizedRelPath: normalizedRelPath,
                isFileInGitDiff: isFileInGitDiff,
                isCodeCanvasVisible: isCodeCanvasVisible,
                supportsTextEditing: supportsTextEditing,
                isCurrentBufferEditable: isCurrentBufferEditable,
                isMarkdownSplit: markdownViewMode == .split,
                wordWrap: preferences.editorWordWrap,
                diagnosticsCount: diagnostics.count,
                showRevealInFinder: showRevealInFinder,
                palette: palette,
                onFind: { handleInspectorFindShortcut() },
                onGoToLine: { openGoToLineBar() },
                onSymbolOutline: { openSymbolOutline() },
                onToggleMarkdownSplit: {
                    setMarkdownViewMode(markdownViewMode == .split ? .preview : .split)
                },
                onToggleWordWrap: { preferences.editorWordWrap.toggle() },
                onOpenGitDiff: {
                    scope.openInspectorTab(.review, title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"), targetId: normalizedRelPath, store: store)
                },
                onInlineAiEdit: {
                    if !isEditingMode { setEditingMode(true) }
                    openInlineAiEdit()
                },
                onLspHover: { line, col in triggerLspHover(line: line, col: col) },
                onLspDefinition: { line, col in triggerLspDefinition(line: line, col: col) },
                onLspReferences: { line, col in triggerLspReferences(line: line, col: col) },
                onLspCodeActions: { line, col in triggerLspCodeActions(line: line, col: col) },
                onLspCompletions: { line, col in triggerLspCompletions(line: line, col: col) },
                onLspRename: { line, col in beginLspRename(line: line, col: col) },
                onLspFormat: { triggerLspFormat() },
                onOpenDiagnostics: {
                    refreshDiagnostics()
                    isDiagnosticsDrawerOpen = true
                },
                onOpenLspServers: {
                    isLspServersPopoverPresented = true
                    refreshLspServers()
                },
                onOpenFimSettings: {
                    isFimSettingsPresented = true
                    loadFimSettingsFromHost()
                },
                onAskSideQuestion: { askSideQuestionAboutFile() },
                onCopyRelativePath: {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(normalizedRelPath, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied relative path"), style: .info)
                },
                onCopyFileContent: {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(documentBox.text, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied file content"), style: .info)
                },
                onSaveAs: { saveFileAsWithPanel(scope: scope) },
                onOpenExternally: { openCurrentFileExternally(scope: scope) },
                onRevealInFinder: { revealCurrentFileInFinder() },
                onReload: { reloadFileFromDisk() }
            )
        }
    }

    @ViewBuilder
    func truncatedReadOnlyBanner(
        file: FfiWorkspaceFile,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        let shownBytes = UInt64(file.content.utf8.count)
        let shownLabel = OrbitCodeEditorLogic.formatByteCount(shownBytes)
        let totalLabel = OrbitCodeEditorLogic.formatByteCount(max(shownBytes, file.sizeBytes))
        let message = OrbitL10n.fmt(
            "Large file preview (%@ of %@ shown) — read-only to prevent truncation.",
            shownLabel,
            totalLabel
        )

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Image(systemName: "doc.badge.ellipsis")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(OrbitL10n.tr("Save Full File…")) {
                    saveFileAsWithPanel(scope: scope)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "doc.badge.ellipsis")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.top, 1)
                    Text(message)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button(OrbitL10n.tr("Save Full File…")) {
                        saveFileAsWithPanel(scope: scope)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.subtleFill)
    }

    @ViewBuilder
    func clickablePathBreadcrumbs(palette: OrbitPalette) -> some View {
        let segments = OrbitCodeEditorLogic.breadcrumbSegments(for: normalizedRelPath)
        let dirSegments = segments.filter(\.isDirectory)
        let fileName = segments.last?.name ?? OrbitPathLogic.basename(normalizedRelPath)

        HStack(spacing: 4) {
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
                            .frame(maxWidth: 68, alignment: .trailing)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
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
        .frame(minWidth: 44, alignment: .leading)
    }

    func revealDirectoryInFilesExplorer(_ folderPath: String) {
        store.workbench.filesRevealDirectoryPath = folderPath
        scope.openInspectorTab(.files, title: OrbitL10n.tr("Files"), store: store)
    }

    @ViewBuilder
    func modeToggleControl(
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
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(palette.subtleFill, in: Capsule())
        }
    }

    // MARK: - Markdown Preview & Multi-Modality Viewports

    @ViewBuilder
    func markdownPreviewViewport(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            if isMarkdownFindBarOpen {
                markdownFindBar(palette: palette)
                OrbitMacHairline()
            }
            OrbitMacMarkdownFilePreviewPane(
                blocks: markdownBlocks,
                blocksRevision: markdownBlocksRevision,
                fallbackDirectivesText: markdownFallbackDirectivesText,
                isLoading: isParsingMarkdownPreview && markdownBlocks.isEmpty,
                fileName: OrbitPathLogic.basename(normalizedRelPath),
                density: preferences.density,
                compact: markdownViewMode == .split,
                highlightQuery: isMarkdownFindBarOpen ? debouncedMarkdownFindQuery : "",
                palette: palette,
                router: markdownRouter
            )
            .equatable()
        }
    }

    @ViewBuilder
    func markdownFindBar(palette: OrbitPalette) -> some View {
        let hasQuery = !markdownFindQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(spacing: 6) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Find in preview…"),
                text: $markdownFindQuery,
                palette: palette,
                isFocused: $markdownFindFieldFocused,
                onEscape: {
                    isMarkdownFindBarOpen = false
                    markdownFindQuery = ""
                    debouncedMarkdownFindQuery = ""
                    markdownFindMatchCount = 0
                }
            )

            if hasQuery {
                Text(markdownFindMatchCount == 1 ? OrbitL10n.tr("1") : "\(markdownFindMatchCount)")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(markdownFindMatchCount > 0 ? palette.fgMuted : palette.warning)
            }

            OrbitInspectorIconButton(
                systemName: "xmark",
                palette: palette,
                size: 20,
                iconSize: 11,
                tooltip: OrbitL10n.tr("Close Find Bar")
            ) {
                isMarkdownFindBarOpen = false
                markdownFindQuery = ""
                debouncedMarkdownFindQuery = ""
                markdownFindMatchCount = 0
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(palette.drawer)
        .onAppear {
            markdownFindFieldFocused = true
        }
    }

    func scheduleDebouncedMarkdownFindCount(query: String) {
        markdownFindTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            debouncedMarkdownFindQuery = ""
            markdownFindMatchCount = 0
            return
        }
        let textSnapshot = documentBox.text
        markdownFindTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let count = await Task.detached(priority: .utility) {
                OrbitCodeEditorLogic.countOccurrences(of: trimmed, in: textSnapshot)
            }.value
            guard !Task.isCancelled else { return }
            debouncedMarkdownFindQuery = trimmed
            markdownFindMatchCount = count
        }
    }

    @ViewBuilder
    func imageViewport(palette: OrbitPalette) -> some View {
        let sc = scope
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
                        mediaKind: "image",
                        hostId: sc.hostId,
                        cwd: sc.effectiveCwd
                    )
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                OrbitInspectorStateView(kind: .loading, title: OrbitL10n.tr("Loading image…"), palette: palette)
            } else if let img = loadedImage {
                let baseW = max(64, img.size.width)
                let baseH = max(64, img.size.height)
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            width: max(64, baseW * imageZoom),
                            height: max(64, baseH * imageZoom)
                        )
                        .padding(16)
                        .onTapGesture(count: 2) {
                            store.openMediaPreview(
                                pathOrUrl: normalizedRelPath,
                                alt: OrbitPathLogic.basename(normalizedRelPath),
                                mediaKind: "image",
                                hostId: sc.hostId,
                                cwd: sc.effectiveCwd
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
    func pdfViewport(palette: OrbitPalette) -> some View {
        let sc = scope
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
                    store.openMediaPreview(
                        pathOrUrl: normalizedRelPath,
                        alt: OrbitPathLogic.basename(normalizedRelPath),
                        mediaKind: "pdf",
                        hostId: sc.hostId,
                        cwd: sc.effectiveCwd
                    )
                }
            }
            .padding(.horizontal, 12)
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
    func avMediaViewport(isVideo: Bool, palette: OrbitPalette) -> some View {
        let sc = scope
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
                        mediaKind: isVideo ? "video" : "audio",
                        hostId: sc.hostId,
                        cwd: sc.effectiveCwd
                    )
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                OrbitInspectorStateView(kind: .loading, title: OrbitL10n.tr("Loading media…"), palette: palette)
            } else if let player = avPlayer {
                if isVideo {
                    OrbitEditorAVPlayerView(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.code)
                } else {
                    VStack(spacing: 16) {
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
    func binaryMetadataViewport(file: FfiWorkspaceFile?, palette: OrbitPalette) -> some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(forPath: normalizedRelPath, isDirectory: false)
        let sc = scope
        VStack(spacing: 16) {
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

    func binaryMetaRow(_ label: String, value: String, palette: OrbitPalette) -> some View {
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
    func mediaErrorPlaceholder(message: String, palette: OrbitPalette) -> some View {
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
}

/// Strictly O(1)-`Equatable` isolated container for Markdown file previews so background store,
/// git, cursor, or Main Stage streaming ticks never re-diff or stall the preview `ScrollView`.
struct OrbitMacMarkdownFilePreviewPane: View, Equatable {
    let blocks: [FfiRichBlock]
    let blocksRevision: UInt64
    let fallbackDirectivesText: String
    let isLoading: Bool
    let fileName: String
    let density: OrbitPlatformDensity
    let compact: Bool
    let highlightQuery: String
    let palette: OrbitPalette
    let router: OrbitMacStageActionRouter

    static func == (lhs: OrbitMacMarkdownFilePreviewPane, rhs: OrbitMacMarkdownFilePreviewPane) -> Bool {
        lhs.blocksRevision == rhs.blocksRevision
            && lhs.isLoading == rhs.isLoading
            && lhs.compact == rhs.compact
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.density == rhs.density
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.router === rhs.router
            && lhs.blocks.count == rhs.blocks.count
            && lhs.fallbackDirectivesText.isEmpty == rhs.fallbackDirectivesText.isEmpty
    }

    var body: some View {
        if isLoading && blocks.isEmpty {
            OrbitInspectorStateView(
                kind: .loading,
                title: OrbitL10n.tr("Loading file…"),
                detail: fileName,
                palette: palette
            )
        } else {
            ScrollView {
                OrbitMacStageMarkdownView(
                    blocks: blocks,
                    fallbackText: fallbackDirectivesText,
                    density: density,
                    compact: compact,
                    highlightQuery: highlightQuery,
                    virtualized: true,
                    contentVersion: blocksRevision,
                    router: router
                )
                .equatable()
                .padding(compact ? 16 : 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(OrbitMacMarkdownScrollViewBridge().allowsHitTesting(false))
            }
            .background(palette.canvas)
        }
    }
}
