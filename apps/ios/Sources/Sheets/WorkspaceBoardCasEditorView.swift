import SwiftUI

// MARK: - Optimistic CAS Collaboration Board (`BOARD.md`, H-43)

extension WorkspaceBoardPanel {
    func collaborationNotesCard(
        board: FfiWorkspaceBoardSnapshot?,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Label(OrbitL10n.tr("Collaboration Board (BOARD.md)"), systemImage: "doc.richtext")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if isEditingRawBoard {
                    Button {
                        if isBoardDraftDirty {
                            showDiscardDraftConfirm = true
                        } else {
                            cancelEditingAndClearDraft()
                        }
                    } label: {
                        Text(OrbitL10n.tr("Cancel"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSavingBoard)

                    if boardCasSupported {
                        Button {
                            isBoardEditorFocused = false
                            Task { await submitBoardSave(forceOverwrite: false) }
                        } label: {
                            HStack(spacing: OrbitSpacing.xs) {
                                if isSavingBoard {
                                    OrbitSpinnerRingView(color: palette.primary, size: 11)
                                }
                                Text(OrbitL10n.tr("Save"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(isSavingBoard ? palette.fgMuted : palette.primary)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingBoard)
                    } else {
                        Button {
                            isBoardEditorFocused = false
                            showLegacyOverwriteConfirm = true
                        } label: {
                            HStack(spacing: OrbitSpacing.xs) {
                                if isSavingBoard {
                                    OrbitSpinnerRingView(color: palette.warning, size: 11)
                                }
                                Text(OrbitL10n.tr("Overwrite"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingBoard)
                    }
                } else {
                    if hasSavedUnsavedDraft {
                        Text(OrbitL10n.tr("Draft"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, OrbitSpacing.xs + 2)
                            .padding(.vertical, 2)
                            .background(palette.warning.opacity(0.14), in: Capsule())
                    }

                    Button {
                        beginEditing(scrollProxy: scrollProxy)
                    } label: {
                        Text(hasSavedUnsavedDraft ? OrbitL10n.tr("Resume Draft") : OrbitL10n.tr("Edit Markdown"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(board == nil ? palette.fgMuted : palette.primary)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(board == nil)
                }
            }

            // Legacy daemon warning banner when `boardCasSupported == false` (H-43)
            if isEditingRawBoard && !boardCasSupported {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Daemon upgrade recommended for safe editing"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                    }
                    Text(OrbitL10n.tr("This host does not support optimistic CAS revision checks. Upgrade orbit daemon or confirm Force Overwrite to save."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                }
                .padding(OrbitSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(palette.isDark ? 0.14 : 0.09))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // Optimistic CAS Conflict Recovery Banner (H-43)
            if isEditingRawBoard && showCasConflictBanner {
                casConflictBannerView
            }

            if let err = saveErrorMessage, !err.isEmpty {
                HStack(spacing: OrbitSpacing.xs + 2) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.danger)
                        .accessibilityHidden(true)
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                    Spacer(minLength: OrbitSpacing.xs)
                    Button {
                        saveErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Dismiss Error"))
                }
                .padding(.leading, OrbitSpacing.sm)
                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if isEditingRawBoard {
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    HStack {
                        Text(OrbitL10n.fmt("Editing from base v%llu", editBaseRevision))
                            .font(OrbitTypography.code(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        if let liveRev = board?.revision, liveRev > editBaseRevision {
                            Text(OrbitL10n.fmt("Remote: v%llu", liveRev))
                                .font(OrbitTypography.code(.medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.warning)
                        }
                    }

                    Picker(OrbitL10n.tr("Editor Mode"), selection: $boardEditorTab) {
                        Text(OrbitL10n.tr("Markdown")).tag(BoardEditorTab.markdown)
                        Text(OrbitL10n.tr("Preview")).tag(BoardEditorTab.preview)
                    }
                    .pickerStyle(.segmented)

                    if boardEditorTab == .markdown {
                        TextEditor(text: $rawBoardDraft)
                            .focused($isBoardEditorFocused)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 220)
                            .padding(OrbitSpacing.sm + 2)
                            .background(palette.code)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                            .disabled(isSavingBoard)
                            .onChange(of: rawBoardDraft) {
                                persistCurrentDraftIfEditing()
                            }
                    } else {
                        let trimmedDraft = rawBoardDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            if trimmedDraft.isEmpty {
                                Text(OrbitL10n.tr("Nothing to preview yet."))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            } else if let preview = editPreviewCache, preview.key == editPreviewTaskKey {
                                if preview.blocks.isEmpty {
                                    Text(OrbitL10n.tr("Nothing to preview yet."))
                                        .font(OrbitTypography.subhead(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                } else {
                                    RichMarkdownView(
                                        blocks: preview.blocks,
                                        fallbackText: trimmedDraft,
                                        workspaceCwd: workspace?.cwd,
                                        rowKey: "board-preview::\(currentHostId)::\(workspaceId)",
                                        blockVersion: "\(preview.key.contentHash):\(preview.key.contentByteCount)"
                                    )
                                }
                            } else {
                                HStack(spacing: OrbitSpacing.sm) {
                                    OrbitSpinnerRingView(color: palette.fgMuted, size: 12)
                                    Text(OrbitL10n.tr("Waiting for the board document…"))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
                        .padding(OrbitSpacing.md)
                        .background(palette.code)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }
                }
            } else if let board {
                let rawTrimmed = board.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if rawTrimmed.isEmpty {
                    Text(OrbitL10n.tr("No shared notes recorded yet. Agents and users can post decisions, contracts, and findings here."))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                } else if let cache = parsedBoardCache,
                          cache.cacheKey.hostId == currentHostId,
                          cache.cacheKey.workspaceId == workspaceId {
                    if cache.sections.isEmpty {
                        RichMarkdownView(
                            blocks: cache.fallbackBlocks,
                            fallbackText: cache.fallbackRaw,
                            workspaceCwd: workspace?.cwd,
                            rowKey: "board-raw::\(currentHostId)::\(workspaceId)",
                            blockVersion: "\(cache.cacheKey.revision):\(cache.cacheKey.contentHash)"
                        )
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(cache.sections.enumerated()), id: \.element.id) { idx, sec in
                                if idx > 0 {
                                    OrbitHairline()
                                        .padding(.vertical, OrbitSpacing.md)
                                }
                                VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
                                    Text(sec.displayTitle)
                                        .font(OrbitTypography.subhead(.semibold))
                                        .foregroundStyle(palette.fgPrimary)

                                    RichMarkdownView(
                                        blocks: sec.blocks,
                                        fallbackText: sec.body,
                                        workspaceCwd: workspace?.cwd,
                                        rowKey: "board-sec::\(currentHostId)::\(workspaceId)::\(sec.id)",
                                        blockVersion: "\(cache.cacheKey.revision):\(cache.cacheKey.contentHash)"
                                    )
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                } else {
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgMuted, size: 12)
                        Text(OrbitL10n.tr("Waiting for the board document…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(.vertical, OrbitSpacing.xs)
                }
            } else {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Waiting for the board document…"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button {
                        store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
                        Task { await loadFallbackBoardAndEvents(force: true) }
                    } label: {
                        Text(OrbitL10n.tr("Retry"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.xs)
        .padding(.bottom, OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    var casConflictBannerView: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.xs + 2) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.danger)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Board Edit Conflict"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                Spacer(minLength: OrbitSpacing.xs)
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        showRemoteComparison.toggle()
                    }
                } label: {
                    Text(showRemoteComparison ? OrbitL10n.tr("Hide Remote") : OrbitL10n.tr("Compare Remote"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Text(
                OrbitL10n.fmt(
                    "BOARD.md was updated to v%llu while you edited v%llu. Merge both versions, reload remote, or force overwrite.",
                    casConflictRevision,
                    editBaseRevision
                )
            )
            .font(OrbitTypography.meta(.regular))
            .monospacedDigit()
            .foregroundStyle(palette.fgPrimary)

            if showRemoteComparison {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    Text(OrbitL10n.fmt("Remote BOARD.md (v%llu)", casConflictRevision))
                        .font(OrbitTypography.meta(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgSecondary)
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(casConflictRemoteContent.isEmpty ? OrbitL10n.tr("(empty)") : casConflictRemoteContent)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 140)
                    .padding(OrbitSpacing.sm)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .padding(.top, OrbitSpacing.xs)
            }

            OrbitFlowLayout(spacing: OrbitSpacing.xs, rowSpacing: 0, alignment: .leading) {
                Button {
                    resolveConflictByMerging()
                } label: {
                    Text(OrbitL10n.tr("Reload & Merge"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: 34)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    resolveConflictByLoadingRemote()
                } label: {
                    Text(OrbitL10n.tr("Load Remote"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: 34)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    showConflictOverwriteConfirm = true
                } label: {
                    Text(OrbitL10n.tr("Overwrite"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: 34)
                        .background(palette.danger, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSavingBoard)
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.xs)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.danger.opacity(0.35), lineWidth: 0.75)
        )
    }

    // MARK: - Board CAS Edit & Conflict Actions (H-43, H-47)

    func restorePersistedDraftIfNeeded() {
        let liveContent = board?.content ?? ""
        if let saved = OrbitBoardDraftStore.shared.draft(hostId: currentHostId, workspaceId: workspaceId) {
            rawBoardDraft = saved.content
            editBaseRevision = saved.baseRevision
            editOriginalContent = liveContent
        } else {
            rawBoardDraft = liveContent
            editBaseRevision = board?.revision ?? 0
            editOriginalContent = liveContent
        }
    }

    func persistCurrentDraftIfEditing() {
        guard isEditingRawBoard, let editingScope else { return }
        // Avoid persisting phantom drafts when the user only peeks at raw Markdown without editing (I22-08).
        if rawBoardDraft == editOriginalContent {
            OrbitBoardDraftStore.shared.clear(
                hostId: editingScope.hostId,
                workspaceId: editingScope.workspaceId
            )
            return
        }
        OrbitBoardDraftStore.shared.save(
            hostId: editingScope.hostId,
            workspaceId: editingScope.workspaceId,
            content: rawBoardDraft,
            baseRevision: editBaseRevision
        )
    }

    func beginEditing(scrollProxy: ScrollViewProxy) {
        let target = boardScope
        guard !target.hostId.isEmpty, let board else { return }
        OrbitHaptics.trigger(.selection)
        editingScope = target
        editOriginalContent = board.content
        if let saved = OrbitBoardDraftStore.shared.draft(hostId: target.hostId, workspaceId: target.workspaceId) {
            rawBoardDraft = saved.content
            editBaseRevision = saved.baseRevision
        } else {
            rawBoardDraft = board.content
            editBaseRevision = board.revision
        }
        boardEditorTab = .markdown
        editPreviewCache = nil
        saveErrorMessage = nil
        showCasConflictBanner = false
        showRemoteComparison = false
        isEditingRawBoard = true
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            scrollProxy.scrollTo("board-editor-anchor", anchor: .top)
        }
        Task { @MainActor in
            if isEditingRawBoard && boardEditorTab == .markdown {
                isBoardEditorFocused = true
            }
        }
    }

    func cancelEditingAndClearDraft() {
        OrbitHaptics.trigger(.selection)
        isBoardEditorFocused = false
        if let editingScope {
            OrbitBoardDraftStore.shared.clear(hostId: editingScope.hostId, workspaceId: editingScope.workspaceId)
        }
        isEditingRawBoard = false
        boardEditorTab = .markdown
        editPreviewCache = nil
        editingScope = nil
        showDiscardDraftConfirm = false
        showCasConflictBanner = false
        showRemoteComparison = false
        casConflictBoardSnapshot = nil
        saveErrorMessage = nil
        let latest = board?.content ?? ""
        rawBoardDraft = latest
        editOriginalContent = latest
    }

    func resolveConflictByMerging() {
        OrbitHaptics.trigger(.selection)
        let merged = OrbitBoardDraftStore.mergeConflictDraft(
            remoteContent: casConflictRemoteContent,
            localDraft: rawBoardDraft
        )
        rawBoardDraft = merged
        editBaseRevision = casConflictRevision
        editOriginalContent = casConflictRemoteContent
        if let snap = casConflictBoardSnapshot {
            fallbackBoard = snap
        }
        persistCurrentDraftIfEditing()
        showCasConflictBanner = false
        showRemoteComparison = false
        boardEditorTab = .markdown
        store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
    }

    func resolveConflictByLoadingRemote() {
        OrbitHaptics.trigger(.selection)
        rawBoardDraft = casConflictRemoteContent
        editBaseRevision = casConflictRevision
        editOriginalContent = casConflictRemoteContent
        if let snap = casConflictBoardSnapshot {
            fallbackBoard = snap
        }
        persistCurrentDraftIfEditing()
        showCasConflictBanner = false
        showRemoteComparison = false
        store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
    }

    func submitBoardSave(forceOverwrite: Bool) async {
        guard isEditingRawBoard, !isSavingBoard, let target = editingScope, target == boardScope,
              let scope = store.captureHostScope(hostId: target.hostId) else {
            return
        }
        if !forceOverwrite && !boardCasSupported {
            showLegacyOverwriteConfirm = true
            return
        }

        saveGeneration &+= 1
        let expectedGen = saveGeneration
        let targetHost = scope.hostId
        let draftToSave = rawBoardDraft
        let expectedRev: UInt64? = forceOverwrite ? nil : editBaseRevision

        isSavingBoard = true
        saveErrorMessage = nil

        // ALWAYS reset spinner in `defer` so transient failures or host switches can NEVER deadlock UI (H-43)
        defer {
            if expectedGen == saveGeneration {
                isSavingBoard = false
            }
        }

        let outcome = await store.updateWorkspaceBoardCas(
            hostId: targetHost,
            workspaceId: target.workspaceId,
            content: draftToSave,
            section: nil,
            expectedRevision: expectedRev,
            updatedBy: "user"
        )

        guard expectedGen == saveGeneration, store.isScopeCurrent(scope), target == boardScope else {
            return
        }

        switch outcome {
        case .stale:
            return
        case let .failure(err):
            saveErrorMessage = err
            OrbitHaptics.trigger(.warning)
        case let .success(res):
            if res.conflict {
                casConflictRevision = res.board.revision
                casConflictRemoteContent = res.board.content
                casConflictBoardSnapshot = res.board
                fallbackBoard = res.board
                showCasConflictBanner = true
                OrbitHaptics.trigger(.warning)
                return
            }
            if res.ok {
                OrbitBoardDraftStore.shared.clear(hostId: targetHost, workspaceId: target.workspaceId)
                fallbackBoard = res.board
                isBoardEditorFocused = false
                isEditingRawBoard = false
                boardEditorTab = .markdown
                editPreviewCache = nil
                editingScope = nil
                showCasConflictBanner = false
                showRemoteComparison = false
                casConflictBoardSnapshot = nil
                saveErrorMessage = nil
                rawBoardDraft = res.board.content
                editOriginalContent = res.board.content
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.fmt("Board saved (v%llu)", res.board.revision))
                store.fetchWorkspaceBoardAndEvents(target.workspaceId, hostId: targetHost)
            } else {
                saveErrorMessage = OrbitL10n.tr("Could not save BOARD.md. Please try again.")
                OrbitHaptics.trigger(.warning)
            }
        }
    }

    // MARK: - 6. Deduplicated Touched Files

    func touchedFilesCard(files: [String]) -> some View {
        let resolvedRootCwd: String? = {
            if let cwd = workspace?.cwd, !cwd.isEmpty {
                return cwd
            }
            if !currentHostId.isEmpty && currentHostId == store.selectedHostId, !store.activeCwd.isEmpty {
                return store.activeCwd
            }
            return nil
        }()
        let displayRootCwd = resolvedRootCwd ?? ""
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(OrbitL10n.fmt("Touched Files (%d)", files.count))
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.bottom, OrbitSpacing.xs)

            VStack(spacing: 0) {
                ForEach(Array(files.prefix(15).enumerated()), id: \.element) { idx, path in
                    if idx > 0 {
                        OrbitHairline().padding(.leading, 26)
                    }
                    let rel = displayRootCwd.isEmpty
                        ? path
                        : OrbitFormatters.shortFileLabel(path, rootCwd: displayRootCwd)
                    Button {
                        guard let rootCwd = resolvedRootCwd else { return }
                        let resolvedPath = OrbitPathLogic.resolveWorkspaceFilePath(path, rootCwd: rootCwd)
                        OrbitHaptics.trigger(.selection)
                        if let onOpenFile {
                            onOpenFile(resolvedPath)
                        } else {
                            store.openWorkspaceFiles(
                                initialPath: resolvedPath,
                                hostId: currentHostId.isEmpty ? nil : currentHostId,
                                rootCwd: rootCwd
                            )
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: OrbitFormatters.semanticFileIcon(for: OrbitPathLogic.basename(path)))
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18)
                                .accessibilityHidden(true)

                            Text(rel)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: OrbitSpacing.xs)

                            Image(systemName: "chevron.right")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, OrbitSpacing.sm)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                        .opacity(resolvedRootCwd == nil ? 0.5 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .disabled(resolvedRootCwd == nil)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.md)
        .padding(.bottom, OrbitSpacing.xs)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - 7. Collapsible Activity Timeline

    func activityTimelineCard(events: [FfiWorkspaceEvent]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Button {
                OrbitHaptics.trigger(.selection)
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    isTimelineExpanded.toggle()
                }
            } label: {
                HStack {
                    Text(OrbitL10n.fmt("Activity Timeline (%d)", events.count))
                        .font(OrbitTypography.meta(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(isTimelineExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, OrbitSpacing.xs)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isTimelineExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))

            if isTimelineExpanded {
                if events.isEmpty {
                    Text(OrbitL10n.tr("No workspace events recorded yet."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.bottom, OrbitSpacing.sm)
                } else {
                    VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                        ForEach(Array(events.reversed().prefix(30))) { ev in
                            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                                Image(systemName: eventIcon(ev.kind))
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(
                                        ev.kind == .conflictWarning
                                            ? palette.warning
                                            : (ev.kind == .conflictResolved ? palette.direct : palette.fgMuted)
                                    )
                                    .frame(width: 16)
                                    .padding(.top, 2)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ev.summary)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(OrbitFormatters.relativeTimeFromRfc3339(ev.createdAtRfc3339))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.top, OrbitSpacing.xs)
                    .padding(.bottom, OrbitSpacing.sm)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.xs)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private func eventIcon(_ kind: FfiWorkspaceEventKind) -> String {
        switch kind {
        case .peerJoined: return "person.badge.plus"
        case .peerFinished: return "checkmark.circle"
        case .boardUpdated: return "doc.richtext"
        case .peerMessage: return "bubble.left.and.bubble.right"
        case .fileEdited: return "pencil"
        case .conflictWarning: return "exclamationmark.triangle.fill"
        case .conflictResolved: return "checkmark.circle.fill"
        case .workspaceMerged: return "arrow.triangle.merge"
        }
    }
}
