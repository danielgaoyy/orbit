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
        OrbitInspectorSegmentedControl(
            segments: [
                .init(
                    value: OrbitMacReviewWorkbenchView.HeaderReviewMode.unstaged,
                    label: OrbitL10n.tr("Unstaged"),
                    countBadge: (!isCompact && unstagedCount > 0) ? "\(unstagedCount)" : nil
                ),
                .init(
                    value: OrbitMacReviewWorkbenchView.HeaderReviewMode.staged,
                    label: OrbitL10n.tr("Staged"),
                    countBadge: (!isCompact && stagedCount > 0) ? "\(stagedCount)" : nil
                ),
                .init(
                    value: OrbitMacReviewWorkbenchView.HeaderReviewMode.turn,
                    label: OrbitL10n.tr("Turn"),
                    countBadge: (!isCompact && turnCount > 0) ? "\(turnCount)" : nil
                ),
            ],
            selection: $selection,
            palette: palette
        )
        .fixedSize()
    }
}

// MARK: - Quiet Hover-Aware Capsule Action Button (Never Wraps Vertically)

struct OrbitReviewHeaderCapsuleButton: View {
    let title: String
    var systemImage: String? = nil
    var isProminent: Bool = false
    var isActive: Bool = false
    var hasIndicatorDot: Bool = false
    var indicatorColor: Color? = nil
    var isDisabled: Bool = false
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let fg: Color = {
            if isDisabled { return palette.fgFaint }
            if isProminent { return palette.onPrimary }
            if isActive || isHovered { return palette.fgPrimary }
            return palette.fgSecondary
        }()
        let bg: Color = {
            if isProminent {
                return isHovered ? palette.primary.opacity(0.88) : palette.primary
            }
            if isActive { return palette.activeRowFill }
            if isHovered && !isDisabled { return palette.activeRowFill.opacity(0.8) }
            return palette.subtleFill.opacity(0.75)
        }()

        Button(action: action) {
            HStack(spacing: 4) {
                if hasIndicatorDot, let indicatorColor {
                    Circle()
                        .fill(indicatorColor)
                        .frame(width: 5, height: 5)
                }
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 11, weight: isProminent || isActive ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(fg)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(bg, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        isProminent ? Color.clear : palette.hairline.opacity(0.75),
                        lineWidth: 0.5
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isDisabled)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
            if isHovered != hovering { isHovered = hovering }
        }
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
        let showBranchName = inspectorWidth >= 520
        let showQuickWrapToggle = inspectorWidth >= 380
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

        OrbitInspectorPaneHeader(palette: palette, height: 34) {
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
                let branchDisplay = review?.branch ?? OrbitL10n.tr("HEAD")
                Button {
                    showBranchPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(showBranchPopover ? palette.fgPrimary : palette.fgMuted)
                        if showBranchName {
                            Text(branchDisplay)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: inspectorWidth >= 640 ? 148 : 104)
                        }
                        if let review, review.ahead > 0, inspectorWidth >= 360 {
                            Text("↑\(review.ahead)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.direct)
                                .fixedSize()
                        }
                    }
                    .padding(.horizontal, showBranchName || (review?.ahead ?? 0) > 0 ? 7 : 0)
                    .frame(minWidth: 24, minHeight: 24, maxHeight: 24)
                    .background(
                        showBranchPopover ? palette.activeRowFill : Color.clear,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("\(OrbitL10n.tr("Switch Git branch…")) (\(branchDisplay))")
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
                    let hasDraft = !commitMessageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if inspectorWidth >= 350 {
                        OrbitReviewHeaderCapsuleButton(
                            title: OrbitL10n.tr("Commit"),
                            isProminent: stagedCount > 0 && !commitDrawerExpanded,
                            isActive: commitDrawerExpanded,
                            hasIndicatorDot: hasDraft && stagedCount == 0,
                            indicatorColor: palette.accentSky,
                            palette: palette
                        ) {
                            commitDrawerExpanded.toggle()
                        }
                        .help(OrbitL10n.tr("Toggle Commit Drawer"))
                    } else {
                        OrbitInspectorIconButton(
                            systemName: "checkmark.circle",
                            help: OrbitL10n.tr("Toggle Commit Drawer"),
                            isActive: commitDrawerExpanded,
                            tint: stagedCount > 0 ? palette.direct : nil,
                            palette: palette
                        ) {
                            commitDrawerExpanded.toggle()
                        }
                    }
                }
            }

            if showQuickWrapToggle {
                OrbitInspectorIconButton(
                    systemName: "text.word.spacing",
                    help: wrapLines ? OrbitL10n.tr("Disable Line Wrap") : OrbitL10n.tr("Wrap Lines"),
                    isActive: wrapLines,
                    palette: palette
                ) {
                    wrapLines.toggle()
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
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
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
        let isCompactBar = inspectorWidth < 360
        let isUltraNarrow = inspectorWidth < 290
        let showStageTextPill = inspectorWidth >= 500
        let showInlineParentDir = inspectorWidth >= 620

        HStack(spacing: isCompactBar ? 4 : 6) {
            Button {
                showFilePickerPopover.toggle()
            } label: {
                HStack(spacing: 5) {
                    if showAllFiles {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.fmt("All Files (%d)", filteredFiles.count))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                    } else if let file = activeDiffFile {
                        let isViewed = viewedPaths.contains(file.path)
                        let basename = OrbitPathLogic.basename(file.path)
                        let parentDir = (file.path as NSString).deletingLastPathComponent
                        Image(
                            systemName: isViewed
                                ? "checkmark.circle.fill"
                                : OrbitFileTreeModel.sfSymbolName(forFilename: basename)
                        )
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isViewed ? palette.direct : palette.fgMuted)
                        .fixedSize()

                        if showInlineParentDir && !parentDir.isEmpty && parentDir != "." {
                            Text("\(OrbitPathLogic.shortPath(parentDir))/")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                                .truncationMode(.head)
                                .frame(maxWidth: 140, alignment: .trailing)
                        }

                        Text(basename)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if !isCompactBar {
                            HStack(spacing: 3) {
                                Text("+\(file.additions)")
                                    .foregroundStyle(palette.added)
                                Text("-\(file.deletions)")
                                    .foregroundStyle(palette.removed)
                            }
                            .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                            .fixedSize()
                        }
                    }

                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.fgFaint)
                        .fixedSize()
                }
                .padding(.horizontal, isCompactBar ? 7 : 9)
                .frame(height: 24)
                .background(
                    showFilePickerPopover ? palette.activeRowFill : palette.subtleFill.opacity(0.75),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(palette.hairline.opacity(0.75), lineWidth: 0.5)
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .help(activeDiffFile?.path ?? OrbitL10n.tr("Switch changed file"))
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

            Spacer(minLength: 4)

            if !showAllFiles, let file = activeDiffFile {
                let isViewed = viewedPaths.contains(file.path)
                let isUntracked = untrackedSet.contains(file.path)

                HStack(spacing: isCompactBar ? 2 : 3) {
                    OrbitInspectorIconButton(
                        systemName: isViewed ? "checkmark.circle.fill" : "checkmark.circle",
                        help: isViewed ? OrbitL10n.tr("Marked as viewed") : OrbitL10n.tr("Mark file as viewed"),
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
                            if showStageTextPill {
                                OrbitReviewHeaderCapsuleButton(
                                    title: OrbitL10n.tr("Unstage"),
                                    isDisabled: isMutating,
                                    palette: palette
                                ) {
                                    unstagePaths(scope: scope, paths: [file.path])
                                }
                            } else {
                                OrbitInspectorIconButton(
                                    systemName: "minus.circle",
                                    help: OrbitL10n.tr("Unstage"),
                                    isDisabled: isMutating,
                                    size: isCompactBar ? 22 : 24,
                                    palette: palette
                                ) {
                                    unstagePaths(scope: scope, paths: [file.path])
                                }
                            }
                        } else {
                            if showStageTextPill {
                                OrbitReviewHeaderCapsuleButton(
                                    title: OrbitL10n.tr("Stage"),
                                    isDisabled: isMutating,
                                    palette: palette
                                ) {
                                    stagePaths(scope: scope, paths: [file.path])
                                }
                            } else {
                                OrbitInspectorIconButton(
                                    systemName: "plus.circle",
                                    help: OrbitL10n.tr("Stage"),
                                    isDisabled: isMutating,
                                    size: isCompactBar ? 22 : 24,
                                    palette: palette
                                ) {
                                    stagePaths(scope: scope, paths: [file.path])
                                }
                            }

                            OrbitInspectorIconButton(
                                systemName: "arrow.uturn.backward",
                                help: OrbitL10n.tr("Discard file changes"),
                                isDisabled: isMutating,
                                hoverTint: palette.danger,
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
                .fixedSize()
            }

            if !showAllFiles && filteredFiles.count > 1, let idx = currentIndex {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 0.5, height: 14)

                HStack(spacing: 1) {
                    OrbitInspectorIconButton(
                        systemName: "chevron.left",
                        help: OrbitL10n.tr("Previous File"),
                        size: isUltraNarrow ? 18 : 22,
                        iconSize: 10,
                        palette: palette
                    ) {
                        let prev = OrbitDiffFindLogic.wrappedIndex(current: idx, delta: -1, total: filteredFiles.count)
                        selectedFilePath = filteredFiles[prev].path
                    }

                    if !isUltraNarrow {
                        Text("\(idx + 1)/\(filteredFiles.count)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                            .fixedSize()
                            .padding(.horizontal, 2)
                    }

                    OrbitInspectorIconButton(
                        systemName: "chevron.right",
                        help: OrbitL10n.tr("Next File"),
                        size: isUltraNarrow ? 18 : 22,
                        iconSize: 10,
                        palette: palette
                    ) {
                        let next = OrbitDiffFindLogic.wrappedIndex(current: idx, delta: 1, total: filteredFiles.count)
                        selectedFilePath = filteredFiles[next].path
                    }
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, isCompactBar ? 8 : 12)
        .frame(height: 34)
        .background(palette.canvas)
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
            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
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
