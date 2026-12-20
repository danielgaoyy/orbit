import AppKit
import Foundation
import SwiftUI

// MARK: - Isolated Leaf Segmented Mode Control (Zero `sessionTurnDiffs` Root Body Subscription)

private struct OrbitReviewModeSegmentedHeaderView: View {
    let store: OrbitMacAppStore
    let scope: OrbitInspectorTabScopeContext
    let unstagedCount: Int
    let stagedCount: Int
    let isCompact: Bool
    @Binding var selection: OrbitMacReviewWorkbenchView.HeaderReviewMode
    let palette: OrbitPalette

    private var turnCount: Int {
        guard !isCompact else { return 0 }
        if let key = scope.sessionScope {
            return store.stagePool.existingStore(for: key)?.sessionTurnDiffs.count ?? 0
        }
        guard scope.matchesActiveStoreHost(store) else { return 0 }
        return store.activeStageStore?.sessionTurnDiffs.count ?? 0
    }

    var body: some View {
        let unstagedLabel = unstagedCount > 0 && !isCompact
            ? "\(OrbitL10n.tr("Unstaged")) \(unstagedCount)"
            : OrbitL10n.tr("Unstaged")
        let stagedLabel = stagedCount > 0 && !isCompact
            ? "\(OrbitL10n.tr("Staged")) \(stagedCount)"
            : OrbitL10n.tr("Staged")
        let turnLabel = turnCount > 0 && !isCompact
            ? "\(OrbitL10n.tr("Turn")) \(turnCount)"
            : OrbitL10n.tr("Turn")

        OrbitInspectorSegmentedControl(
            options: [
                (value: OrbitMacReviewWorkbenchView.HeaderReviewMode.unstaged, label: unstagedLabel),
                (value: OrbitMacReviewWorkbenchView.HeaderReviewMode.staged, label: stagedLabel),
                (value: OrbitMacReviewWorkbenchView.HeaderReviewMode.turn, label: turnLabel),
            ],
            selection: $selection,
            palette: palette
        )
    }
}

// MARK: - Row 1 Header, Responsive Row 2 File Selector (`320pt` & `~236pt` Safe) & Scoped Conflict Banner

extension OrbitMacReviewWorkbenchView {

    private func scopedAgentWorktreeBranch(for scope: OrbitInspectorTabScopeContext) -> String? {
        guard !scope.hostId.isEmpty, !scope.agentId.isEmpty else { return nil }
        if let card = store.fleet.hostDetailsById[scope.hostId]?.agents.first(where: { $0.agentId == scope.agentId }) {
            return card.worktreeBranch
        }
        if let key = scope.sessionScope {
            return store.stagePool.existingStore(for: key)?.agentCard?.worktreeBranch
        }
        return nil
    }

    @ViewBuilder
    func paneHeaderRow(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        wsKey: String,
        review: FfiGitReview?,
        unstagedCount: Int,
        stagedCount: Int,
        patrolReport: OrbitPatrolReport?,
        patrolRunning: Bool,
        activeDiffFile: FfiDiffFile?,
        inspectorWidth: CGFloat
    ) -> some View {
        let isCompact = inspectorWidth < 400
        let scopedStashes = store.workbench.gitStashesByWorkspaceKey[wsKey] ?? []
        let modeBinding = Binding<HeaderReviewMode>(
            get: { currentHeaderMode },
            set: { nextMode in
                switch nextMode {
                case .unstaged:
                    reviewScope = .workingTree
                    showStaged = false
                case .staged:
                    reviewScope = .workingTree
                    showStaged = true
                case .turn:
                    reviewScope = .sessionTurns
                }
            }
        )

        OrbitInspectorPaneHeader(palette: palette) {
            OrbitReviewModeSegmentedHeaderView(
                store: store,
                scope: scope,
                unstagedCount: unstagedCount,
                stagedCount: stagedCount,
                isCompact: isCompact,
                selection: modeBinding,
                palette: palette
            )
        } trailing: {
            if review?.isGitRepo == true, let cwd = scope.validCwd {
                Button {
                    showBranchPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        if inspectorWidth >= 375 {
                            Text(review?.branch ?? OrbitL10n.tr("HEAD"))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: inspectorWidth >= 460 ? 110 : 68)
                        }
                        if let review, review.ahead > 0, inspectorWidth >= 360 {
                            Text("↑\(review.ahead)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.direct)
                        }
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .background(
                        showBranchPopover ? palette.activeRowFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .help(review?.branch ?? OrbitL10n.tr("Switch Git branch…"))
                .popover(isPresented: $showBranchPopover, arrowEdge: .bottom) {
                    OrbitMacGitBranchSwitcherPopover(
                        store: store,
                        preferences: preferences,
                        hostId: scope.hostId,
                        cwd: cwd,
                        currentBranch: review?.branch
                    ) {
                        showBranchPopover = false
                    }
                }

                if reviewScope == .workingTree {
                    let hasDraftOrStaged = stagedCount > 0
                        || !commitMessageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button {
                        commitDrawerExpanded.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            if hasDraftOrStaged {
                                Circle()
                                    .fill(stagedCount > 0 ? palette.direct : palette.accentSky)
                                    .frame(width: 5, height: 5)
                            }
                            if inspectorWidth >= 340 {
                                Text(OrbitL10n.tr("Commit"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(commitDrawerExpanded ? palette.fgPrimary : palette.fgSecondary)
                            } else {
                                Image(systemName: "checkmark.circle")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(commitDrawerExpanded ? palette.fgPrimary : palette.fgSecondary)
                            }
                        }
                        .padding(.horizontal, inspectorWidth >= 340 ? 7 : 5)
                        .frame(height: 24)
                        .background(
                            commitDrawerExpanded ? palette.activeRowFill : palette.subtleFill.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Toggle Commit Drawer"))
                }
            }

            Menu {
                Section(OrbitL10n.tr("Diff View")) {
                    Button {
                        preferences.diffLayoutMode = .unified
                    } label: {
                        if preferences.diffLayoutMode == .unified {
                            Label(OrbitL10n.tr("Unified Diff"), systemImage: "checkmark")
                        } else {
                            Text(OrbitL10n.tr("Unified Diff"))
                        }
                    }

                    Button {
                        preferences.diffLayoutMode = .split
                    } label: {
                        if preferences.diffLayoutMode == .split {
                            Label(OrbitL10n.tr("Side-by-Side Diff"), systemImage: "checkmark")
                        } else {
                            Text(OrbitL10n.tr("Side-by-Side Diff"))
                        }
                    }

                    Button {
                        wrapLines.toggle()
                    } label: {
                        if wrapLines {
                            Label(OrbitL10n.tr("Wrap Lines"), systemImage: "checkmark")
                        } else {
                            Text(OrbitL10n.tr("Wrap Lines"))
                        }
                    }

                    Button {
                        showFindBar = true
                        findFocusNonce &+= 1
                    } label: {
                        Label(OrbitL10n.tr("Find in Diff (⌘F)"), systemImage: "magnifyingglass")
                    }
                }

                if review?.isGitRepo == true {
                    Divider()
                    Section(OrbitL10n.tr("Git Actions")) {
                        if unstagedCount > 0 {
                            Button {
                                stageAll(scope: scope)
                            } label: {
                                Label(OrbitL10n.tr("Stage All Changes"), systemImage: "plus.circle")
                            }
                            .disabled(isMutating)
                        }

                        if stagedCount > 0 {
                            Button {
                                unstageAll(scope: scope)
                            } label: {
                                Label(OrbitL10n.tr("Unstage All Changes"), systemImage: "minus.circle")
                            }
                            .disabled(isMutating)
                        }

                        Button {
                            showStashPopover = true
                        } label: {
                            let countSuffix = scopedStashes.isEmpty ? "" : " (\(scopedStashes.count))"
                            Label("\(OrbitL10n.tr("Stashes & Rebase"))\(countSuffix)", systemImage: "tray.full")
                        }

                        Button {
                            showCreatePrSheet = true
                        } label: {
                            Label(OrbitL10n.tr("Create Pull Request…"), systemImage: "arrow.triangle.pull")
                        }

                        Button {
                            if patrolReport == nil && !patrolRunning, let cwd = scope.validCwd {
                                showPatrolPanel = true
                                Task { @MainActor in
                                    _ = await store.runPrPatrolAndStoreReport(hostId: scope.hostId, cwd: cwd)
                                }
                            } else {
                                showPatrolPanel.toggle()
                            }
                        } label: {
                            let badge = patrolReport.map { $0.findings.isEmpty ? "" : " (\($0.findings.count))" } ?? ""
                            Label("\(OrbitL10n.tr("Orbit Patrol Review"))\(badge)", systemImage: "shield.lefthalf.filled")
                        }

                        if !scope.agentId.isEmpty, !scope.hostId.isEmpty {
                            let isWorktree = scopedAgentWorktreeBranch(for: scope)?.isEmpty == false
                            Button {
                                store.openWorktreeHandoffSheet(
                                    hostId: scope.hostId,
                                    agentId: scope.agentId,
                                    direction: isWorktree ? .worktreeToLocal : .localToWorktree
                                )
                            } label: {
                                Label(
                                    isWorktree ? OrbitL10n.tr("Apply Worktree to Local…") : OrbitL10n.tr("Move to Isolated Worktree…"),
                                    systemImage: isWorktree ? "arrow.down.left.circle" : "arrow.up.right.circle"
                                )
                            }
                        }
                    }
                }

                if let file = activeDiffFile {
                    Divider()
                    Button {
                        askBtwAboutFile(scope: scope, file: file)
                    } label: {
                        Label(OrbitL10n.tr("Ask /btw about Diff"), systemImage: "bubble.left.and.text.bubble.right")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 26, height: 26)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Review Options"))
            .popover(isPresented: $showStashPopover, arrowEdge: .bottom) {
                if let cwd = scope.validCwd {
                    OrbitMacGitStashAndRebasePopover(
                        store: store,
                        preferences: preferences,
                        hostId: scope.hostId,
                        cwd: cwd
                    ) {
                        showStashPopover = false
                    }
                }
            }
        }
    }

    // MARK: - Row 2: Responsive Compact File Selector & Action Bar (`320pt` & `~236pt` Dual-Split Safe)

    @ViewBuilder
    func compactFileSelectorBar(
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette,
        rawFiles: [FfiDiffFile],
        filteredFiles: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        viewedPaths: Set<String>,
        scopeKey: String,
        review: FfiGitReview?,
        inspectorWidth: CGFloat
    ) -> some View {
        let untrackedSet = Set((review?.changedFiles ?? []).filter { Self.isUntrackedEntry($0) }.map(\.path))
        let currentIndex = activeDiffFile.flatMap { cur in
            filteredFiles.firstIndex(where: { $0.path == cur.path })
        }
        let isCompactBar = inspectorWidth < 380
        let isUltraNarrow = inspectorWidth < 290

        HStack(spacing: isCompactBar ? 4 : 6) {
            Button {
                showFilePickerPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    if showAllFiles {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.fmt("All Files (%d)", filteredFiles.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                    } else if let file = activeDiffFile {
                        let isViewed = viewedPaths.contains(file.path)
                        Image(
                            systemName: isViewed
                                ? "checkmark.circle.fill"
                                : OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path))
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(isViewed ? palette.direct : palette.fgMuted)

                        Text(OrbitPathLogic.basename(file.path))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if !isCompactBar {
                            Text("+\(file.additions)")
                                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                .foregroundStyle(palette.added)
                            Text("-\(file.deletions)")
                                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                .foregroundStyle(palette.removed)
                        }
                    }

                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgFaint)
                }
                .padding(.horizontal, isCompactBar ? 6 : 8)
                .frame(height: 24)
                .background(
                    showFilePickerPopover ? palette.activeRowFill : palette.subtleFill.opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .popover(isPresented: $showFilePickerPopover, arrowEdge: .bottom) {
                OrbitReviewFilePickerPopover(
                    rawFiles: rawFiles,
                    filterQuery: $fileFilterQuery,
                    showAllFiles: $showAllFiles,
                    selectedFilePath: $selectedFilePath,
                    viewedPaths: viewedPaths,
                    untrackedPaths: untrackedSet,
                    palette: palette,
                    onSelectFile: { file in
                        showAllFiles = false
                        selectedFilePath = file.path
                        showFilePickerPopover = false
                    },
                    onSelectAll: {
                        showAllFiles = true
                        showFilePickerPopover = false
                    }
                )
            }

            Spacer(minLength: 2)

            if !showAllFiles, let file = activeDiffFile {
                let isViewed = viewedPaths.contains(file.path)
                let isUntracked = untrackedSet.contains(file.path)

                OrbitInspectorIconButton(
                    systemName: isViewed ? "checkmark.circle.fill" : "circle",
                    help: OrbitL10n.tr("Mark file as viewed"),
                    isActive: isViewed,
                    tint: isViewed ? palette.direct : nil,
                    size: isCompactBar ? 22 : 24,
                    palette: palette
                ) {
                    var set = store.workbench.viewedDiffPathsByScopeKey[scopeKey] ?? []
                    if isViewed {
                        set.remove(file.path)
                    } else {
                        set.insert(file.path)
                    }
                    store.workbench.viewedDiffPathsByScopeKey[scopeKey] = set
                }

                if reviewScope == .workingTree {
                    if showStaged {
                        if isCompactBar {
                            OrbitInspectorIconButton(
                                systemName: "minus.circle",
                                help: OrbitL10n.tr("Unstage"),
                                isDisabled: isMutating,
                                size: 22,
                                palette: palette
                            ) {
                                unstagePaths(scope: scope, paths: [file.path])
                            }
                        } else {
                            Button {
                                unstagePaths(scope: scope, paths: [file.path])
                            } label: {
                                Text(OrbitL10n.tr("Unstage"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, 7)
                                    .frame(height: 22)
                                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(isMutating)
                        }
                    } else {
                        if isCompactBar {
                            OrbitInspectorIconButton(
                                systemName: "plus.circle",
                                help: OrbitL10n.tr("Stage"),
                                isDisabled: isMutating,
                                size: 22,
                                palette: palette
                            ) {
                                stagePaths(scope: scope, paths: [file.path])
                            }
                        } else {
                            Button {
                                stagePaths(scope: scope, paths: [file.path])
                            } label: {
                                Text(OrbitL10n.tr("Stage"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, 7)
                                    .frame(height: 22)
                                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(isMutating)
                        }

                        OrbitInspectorIconButton(
                            systemName: "arrow.uturn.backward",
                            help: OrbitL10n.tr("Discard file changes"),
                            isDisabled: isMutating,
                            size: isCompactBar ? 22 : 24,
                            palette: palette
                        ) {
                            pendingDiscardFile = (path: file.path, isUntracked: isUntracked)
                        }
                    }
                }

                OrbitInspectorIconButton(
                    systemName: "doc.text",
                    help: OrbitL10n.tr("Open File"),
                    size: isCompactBar ? 22 : 24,
                    palette: palette
                ) {
                    scope.openFileAtLocation(path: file.path, store: store)
                }
            }

            if !showAllFiles && filteredFiles.count > 1, let idx = currentIndex {
                HStack(spacing: 1) {
                    Button {
                        let prev = OrbitDiffFindLogic.wrappedIndex(current: idx, delta: -1, total: filteredFiles.count)
                        selectedFilePath = filteredFiles[prev].path
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: isUltraNarrow ? 16 : 20, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Previous File"))

                    if !isUltraNarrow {
                        Text("\(idx + 1)/\(filteredFiles.count)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgFaint)
                            .fixedSize()
                    }

                    Button {
                        let next = OrbitDiffFindLogic.wrappedIndex(current: idx, delta: 1, total: filteredFiles.count)
                        selectedFilePath = filteredFiles[next].path
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: isUltraNarrow ? 16 : 20, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Next File"))
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, isCompactBar ? 8 : 10)
        .frame(height: 32)
        .background(palette.drawer)
    }

    // MARK: - Scoped Conflict / Rebase Banner (`P2-INSP-01`)

    func shouldShowConflictBar(wsKey: String) -> Bool {
        if !(store.workbench.gitConflictsByWorkspaceKey[wsKey] ?? []).isEmpty { return true }
        if let rebase = store.workbench.gitRebaseStatusByWorkspaceKey[wsKey] {
            return rebase.inProgress || rebase.mergeInProgress || rebase.cherryPickInProgress
        }
        return false
    }

    @ViewBuilder
    func conflictAndRebaseBanner(
        scope: OrbitInspectorTabScopeContext,
        wsKey: String,
        palette: OrbitPalette,
        inspectorWidth: CGFloat
    ) -> some View {
        let scopedConflicts = store.workbench.gitConflictsByWorkspaceKey[wsKey] ?? []
        let rebase = store.workbench.gitRebaseStatusByWorkspaceKey[wsKey]
        let conflictCount = max(scopedConflicts.count, rebase?.conflictedFiles.count ?? 0)
        let isNarrow = inspectorWidth < 430

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: conflictCount > 0 ? "exclamationmark.triangle.fill" : "arrow.triangle.merge")
                    .font(.system(size: 13))
                    .foregroundStyle(conflictCount > 0 ? palette.danger : palette.warning)

                Text(
                    rebase?.inProgress == true
                        ? OrbitL10n.tr("Rebase in progress")
                        : (conflictCount > 0
                            ? OrbitL10n.fmt("%d conflicted file(s)", conflictCount)
                            : OrbitL10n.tr("Merge in progress"))
                )
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

                Spacer(minLength: 4)

                if !isNarrow {
                    conflictBannerButtons(
                        scope: scope,
                        scopedConflicts: scopedConflicts,
                        conflictCount: conflictCount,
                        rebase: rebase
                    )
                }
            }

            if isNarrow {
                HStack(spacing: 6) {
                    conflictBannerButtons(
                        scope: scope,
                        scopedConflicts: scopedConflicts,
                        conflictCount: conflictCount,
                        rebase: rebase
                    )
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background((conflictCount > 0 ? palette.danger : palette.warning).opacity(0.11))
    }

    @ViewBuilder
    private func conflictBannerButtons(
        scope: OrbitInspectorTabScopeContext,
        scopedConflicts: [GitConflictFile],
        conflictCount: Int,
        rebase: GitRebaseStatus?
    ) -> some View {
        if conflictCount > 0 {
            Button {
                let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                    conflicts: scopedConflicts,
                    rebaseStatus: rebase
                )
                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                store.showToast(OrbitL10n.tr("Sent conflict context to Composer"), style: .info)
            } label: {
                Label(OrbitL10n.tr("Ask Agent"), systemImage: "sparkles")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(OrbitL10n.tr("Resolve…")) {
                showConflictSheet = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }

        if rebase?.inProgress == true {
            Button(OrbitL10n.tr("Continue")) {
                Task { @MainActor in
                    await store.gitContinueOrAbortRebase(
                        abort: false,
                        hostId: scope.hostId,
                        cwd: scope.effectiveCwd
                    )
                    if let cwd = scope.validCwd {
                        OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: scope.hostId, cwd: cwd)
                    }
                }
            }
            .controlSize(.mini)
            .disabled(conflictCount > 0)

            Button(OrbitL10n.tr("Skip")) {
                pendingRebaseActionConfirm = "skip"
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Abort"), role: .destructive) {
                pendingRebaseActionConfirm = "abort"
            }
            .controlSize(.mini)
        }
    }
}
