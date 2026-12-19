import AppKit
import Foundation
import SwiftUI

// MARK: - Full Native Git Review Workbench (*Orbital Quiet Precision*, Tauri 2-Row Header Parity)

struct OrbitMacReviewWorkbenchView: View {
    enum ReviewScope: String, CaseIterable {
        case workingTree
        case sessionTurns
    }

    private enum HeaderReviewMode: String, Hashable {
        case unstaged
        case staged
        case turn
    }

    typealias DiffLayoutMode = OrbitMacWindowPreferences.DiffLayoutMode

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0
    let initialSelectedPath: String?

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0,
        initialSelectedPath: String? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.tab = tab
        self.paneSlot = paneSlot
        self.initialSelectedPath = initialSelectedPath ?? tab?.targetId
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Per-scope persisted state (`OrbitReviewScopeViewState`)
    @State private var reviewScope: ReviewScope = .workingTree
    @State private var showStaged: Bool = false
    @State private var wrapLines: Bool = false
    @State private var showAllFiles: Bool = false
    @State private var selectedFilePath: String?
    @State private var fileFilterQuery: String = ""
    @State private var collapsedFilePaths: Set<String> = []
    @State private var commitDrawerExpanded: Bool = false
    @State private var commitMessageDraft: String = ""
    @State private var amendCommit: Bool = false
    @State private var loadedScopeKey: String? = nil
    @State private var lastAppliedInitialPath: String? = nil
    @State private var lastFocusNonce: UInt64 = 0

    // Popovers, Panels, Sheets & Inline Confirmations
    @State private var showFilePickerPopover: Bool = false
    @State private var showBranchPopover: Bool = false
    @State private var showStashPopover: Bool = false
    @State private var showPatrolPanel: Bool = false
    @State private var showCreatePrSheet: Bool = false
    @State private var showConflictSheet: Bool = false
    @State private var isMutating: Bool = false
    @State private var pendingDiscardFile: (path: String, isUntracked: Bool)?
    @State private var pendingDiscardHunk: (path: String, hunk: OrbitDiffHunk)?
    @State private var pendingRebaseActionConfirm: String?
    @State private var scopedPrStatus: FfiPrStatusView? = nil

    // Multi-line inline comments
    @State private var activeCommentAnchor: OrbitInlineCommentAnchor?
    @State private var inlineCommentDraftText: String = ""

    // Floating Find-in-Diff bar (`⌘F`)
    @State private var showFindBar: Bool = false
    @State private var findQuery: String = ""
    @State private var findCaseSensitive: Bool = false
    @State private var activeFindMatchIndex: Int = 0
    @State private var findFocusNonce: UInt64 = 0

    // Expandable hidden context gaps
    @State private var expandedGapLinesById: [String: Int] = [:]
    @State private var loadingGapIds: Set<String> = []

    // Inline Patrol expanded cards
    @State private var expandedPatrolFindingIds: Set<String> = []

    // Side-by-side synchronized horizontal scroll
    @State private var sbsHorizontalOffset: CGFloat = 0

    // Keyboard `[` / `]` hunk/file cursor
    @State private var activeJumpTargetIndex: Int? = nil

    // Bounded LRU diff render cache
    @State private var renderCache = OrbitReviewDiffRenderCache()
    @State private var renderCacheRevision: UInt64 = 0
    @State private var loadingUntrackedPaths: Set<String> = []

    private var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var currentHeaderMode: HeaderReviewMode {
        if reviewScope == .sessionTurns { return .turn }
        return showStaged ? .staged : .unstaged
    }

    private var currentScopeViewState: OrbitReviewScopeViewState {
        var state = OrbitReviewScopeViewState()
        state.reviewScopeRaw = reviewScope.rawValue
        state.showStaged = showStaged
        state.wrapLines = wrapLines
        state.showAllFiles = showAllFiles
        state.fileFilterQuery = fileFilterQuery
        state.selectedFilePath = selectedFilePath
        state.collapsedFilePaths = collapsedFilePaths
        state.commitDrawerExpanded = commitDrawerExpanded
        state.commitMessageDraft = commitMessageDraft
        state.amendCommit = amendCommit
        return state
    }

    private var diffCodeFontSize: CGFloat {
        max(12, preferences.density.codeFontSize)
    }

    private func resolvedSessionTurnDiffs(for scope: OrbitInspectorTabScopeContext) -> [FfiDiffFile] {
        if let key = scope.sessionScope {
            if let stage = store.stagePool.existingStore(for: key) {
                return stage.sessionTurnDiffs
            }
        }
        return store.activeStageStore?.sessionTurnDiffs ?? []
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = scopeContext
        let validCwd = scope.validCwd ?? ""
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: scope.hostId, cwd: validCwd)
        let scopeKey = scope.inspectorScopeKey
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible

        let review = scope.isHomeOrInvalidCwd
            ? nil
            : store.gitReview(hostId: scope.hostId, cwd: scope.validCwd, staged: showStaged)
        let reviewPhase = scope.isHomeOrInvalidCwd
            ? OrbitLoadPhase.idle
            : store.gitReviewPhase(hostId: scope.hostId, cwd: scope.validCwd, staged: showStaged)
        let unstagedSnapshot = scope.isHomeOrInvalidCwd
            ? nil
            : store.gitReview(hostId: scope.hostId, cwd: scope.validCwd, staged: false)

        let sessionDiffs = resolvedSessionTurnDiffs(for: scope)
        let workingDiffs = buildWorkingDiffs(review: review, wsKey: wsKey)
        let rawFiles = reviewScope == .workingTree ? workingDiffs : sessionDiffs
        let filteredFiles = filterDiffFiles(rawFiles)
        let activePath = selectedFilePath ?? initialSelectedPath ?? filteredFiles.first?.path
        let activeDiffFile = filteredFiles.first(where: { $0.path == activePath }) ?? filteredFiles.first
        let viewedPaths = store.workbench.viewedDiffPathsByScopeKey[scopeKey] ?? []
        let reviewComments = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
        let commentsByLineKey = OrbitDiffInlineIndexing.indexComments(reviewComments)
        let patrolReport = store.ui.patrolReportByWorkspaceKey[wsKey]
        let patrolFindings = patrolReport?.findings ?? []
        let patrolRunning = store.workbench.isPatrolRunningByWorkspaceKey[wsKey] ?? false

        let unstagedCount = store.workbench.gitUnstagedCountByWorkspaceKey[wsKey]
            ?? ((unstagedSnapshot ?? review)?.changedFiles.filter { !$0.staged || $0.untracked }.count ?? 0)
        let stagedCount = store.workbench.gitStagedCountByWorkspaceKey[wsKey]
            ?? ((unstagedSnapshot ?? review)?.changedFiles.filter(\.staged).count ?? 0)
        let prStatus = scopedPrStatus

        GeometryReader { rootGeo in
            let inspectorWidth = max(300, rootGeo.size.width)

            VStack(spacing: 0) {
                // Row 1: Single 36pt Quiet Header ([Unstaged | Staged | Turn] + Branch + Commit + ⋯)
                paneHeaderRow(
                    palette: palette,
                    scope: scope,
                    review: review,
                    unstagedCount: unstagedCount,
                    stagedCount: stagedCount,
                    turnCount: sessionDiffs.count,
                    patrolReport: patrolReport,
                    patrolRunning: patrolRunning,
                    activeDiffFile: activeDiffFile,
                    inspectorWidth: inspectorWidth
                )

                // Compact Inline Commit Drawer (0pt when collapsed)
                if commitDrawerExpanded,
                   reviewScope == .workingTree,
                   review?.isGitRepo == true,
                   let cwd = scope.validCwd
                {
                    OrbitMacReviewCommitFooter(
                        store: store,
                        palette: palette,
                        hostId: scope.hostId,
                        cwd: cwd,
                        wsKey: wsKey,
                        isMutating: $isMutating,
                        isExpanded: $commitDrawerExpanded,
                        commitMessageDraft: $commitMessageDraft,
                        amendLastCommit: $amendCommit,
                        showStaged: showStaged,
                        stagedCount: stagedCount,
                        unstagedCount: unstagedCount,
                        aheadCount: Int(review?.ahead ?? 0),
                        onStageAll: { stageAll(scope: scope) },
                        onUnstageAll: { unstageAll(scope: scope) }
                    )
                    OrbitMacHairline()
                }

                // Inline Destructive Confirmations (Zero blocking modals)
                if let discardTarget = pendingDiscardFile {
                    OrbitInspectorInlineConfirmBar(
                        message: discardTarget.isUntracked
                            ? OrbitL10n.fmt("Delete untracked \"%@\"?", OrbitPathLogic.basename(discardTarget.path))
                            : OrbitL10n.fmt("Discard changes in \"%@\"?", OrbitPathLogic.basename(discardTarget.path)),
                        confirmTitle: OrbitL10n.tr("Discard"),
                        isDestructive: true,
                        palette: palette,
                        onConfirm: {
                            pendingDiscardFile = nil
                            discardFile(scope: scope, path: discardTarget.path, includeUntracked: discardTarget.isUntracked)
                        },
                        onCancel: { pendingDiscardFile = nil }
                    )
                    OrbitMacHairline()
                }

                if let hunkTarget = pendingDiscardHunk {
                    OrbitInspectorInlineConfirmBar(
                        message: OrbitL10n.fmt("Discard hunk in \"%@\"?", OrbitPathLogic.basename(hunkTarget.path)),
                        confirmTitle: OrbitL10n.tr("Discard Hunk"),
                        isDestructive: true,
                        palette: palette,
                        onConfirm: {
                            pendingDiscardHunk = nil
                            applyHunk(scope: scope, filePath: hunkTarget.path, hunk: hunkTarget.hunk, reverse: true, cached: false)
                        },
                        onCancel: { pendingDiscardHunk = nil }
                    )
                    OrbitMacHairline()
                }

                if let rebaseAction = pendingRebaseActionConfirm {
                    OrbitInspectorInlineConfirmBar(
                        message: rebaseAction == "abort"
                            ? OrbitL10n.tr("Abort active rebase?")
                            : OrbitL10n.tr("Skip current rebase commit?"),
                        confirmTitle: rebaseAction == "abort" ? OrbitL10n.tr("Abort") : OrbitL10n.tr("Skip"),
                        isDestructive: true,
                        palette: palette,
                        onConfirm: {
                            pendingRebaseActionConfirm = nil
                            Task { @MainActor in
                                if rebaseAction == "abort" {
                                    await store.gitContinueOrAbortRebase(abort: true)
                                } else {
                                    await store.gitSkipRebaseStep(expectedStep: store.workbench.activeGitRebaseStatus?.currentStep)
                                }
                                if let cwd = scope.validCwd {
                                    OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: scope.hostId, cwd: cwd)
                                }
                            }
                        },
                        onCancel: { pendingRebaseActionConfirm = nil }
                    )
                    OrbitMacHairline()
                }

                // PR Status Bar (0pt when no PR exists)
                if reviewScope == .workingTree,
                   let prStatus,
                   prStatus.availability == .available
                {
                    OrbitMacGitPrStatusBarView(
                        store: store,
                        prStatus: prStatus,
                        palette: palette
                    )
                    OrbitMacHairline()
                }

                // Conflict / Rebase Banner
                if shouldShowConflictBar {
                    conflictAndRebaseBanner(scope: scope, palette: palette, inspectorWidth: inspectorWidth)
                    OrbitMacHairline()
                }

                // Orbit Patrol Panel
                if showPatrolPanel, let cwd = scope.validCwd {
                    OrbitMacPatrolReportPanelView(
                        store: store,
                        hostId: scope.hostId,
                        cwd: cwd,
                        palette: palette,
                        report: patrolReport,
                        metadata: store.workbench.patrolMetadataByWorkspaceKey[wsKey],
                        isRunning: patrolRunning,
                        onJumpToFileLine: { path, startLine, endLine in
                            store.openFileAtLocation(path: path, line: startLine, endLine: endLine)
                        },
                        onClose: { showPatrolPanel = false }
                    )
                    OrbitMacHairline()
                }

                // Main Diff Viewport
                mainBodyContent(
                    scope: scope,
                    review: review,
                    reviewPhase: reviewPhase,
                    rawFiles: rawFiles,
                    filteredFiles: filteredFiles,
                    activeDiffFile: activeDiffFile,
                    wsKey: wsKey,
                    scopeKey: scopeKey,
                    viewedPaths: viewedPaths,
                    reviewComments: reviewComments,
                    commentsByLineKey: commentsByLineKey,
                    patrolFindings: patrolFindings,
                    inspectorWidth: inspectorWidth,
                    palette: palette
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            restoreScopeState(for: scopeKey, preferSavedSelection: initialSelectedPath == nil)
            lastFocusNonce = tab?.focusNonce ?? 0
        }
        .onDisappear {
            if let loaded = loadedScopeKey {
                store.workbench.storeReviewViewState(currentScopeViewState, forScopeKey: loaded)
            }
        }
        .onChange(of: scopeKey) { oldKey, newKey in
            if loadedScopeKey == oldKey {
                store.workbench.storeReviewViewState(currentScopeViewState, forScopeKey: oldKey)
            }
            activeCommentAnchor = nil
            inlineCommentDraftText = ""
            sbsHorizontalOffset = 0
            activeJumpTargetIndex = nil
            scopedPrStatus = nil
            restoreScopeState(for: newKey, preferSavedSelection: true)
        }
        .onChange(of: currentScopeViewState) { _, next in
            guard loadedScopeKey == scopeKey else { return }
            if store.workbench.reviewViewStateByScopeKey[scopeKey] != next {
                store.workbench.storeReviewViewState(next, forScopeKey: scopeKey)
            }
        }
        .onChange(of: initialSelectedPath) { _, nextPath in
            guard let nextPath, !nextPath.isEmpty, nextPath != lastAppliedInitialPath else { return }
            selectedFilePath = nextPath
            showAllFiles = false
            lastAppliedInitialPath = nextPath
        }
        .onChange(of: tab?.focusNonce ?? 0) { _, nextNonce in
            guard nextNonce != lastFocusNonce else { return }
            lastFocusNonce = nextNonce
            if let target = tab?.targetId, !target.isEmpty {
                selectedFilePath = target
                showAllFiles = false
                lastAppliedInitialPath = target
            }
        }
        .onChange(of: store.workbench.inspectorFindFocusNonce) { _, _ in
            guard OrbitInspectorTabScopeContext.isSlotFocused(paneSlot: paneSlot, store: store) else { return }
            showFindBar = true
            findFocusNonce &+= 1
        }
        .onChange(of: selectedFilePath) { _, _ in
            sbsHorizontalOffset = 0
            activeJumpTargetIndex = nil
        }
        .onChange(of: wrapLines) { _, _ in
            sbsHorizontalOffset = 0
        }
        // Scoped Git status + diff request (keeps Unstaged & Staged isolated)
        .task(id: "git-review::\(scope.hostId)::\(validCwd)::\(showStaged ? 1 : 0)") {
            guard !scope.hostId.isEmpty, let cwd = scope.validCwd else { return }
            store.requestGitReview(hostId: scope.hostId, cwd: cwd, staged: showStaged)
            if !showStaged && store.gitReview(hostId: scope.hostId, cwd: cwd, staged: true) == nil {
                // Keep staged count hydrated for the header pill without overwriting unstaged mode.
                store.requestGitReview(hostId: scope.hostId, cwd: cwd, staged: true)
            }
            _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(
                store: store,
                hostId: scope.hostId,
                cwd: cwd
            )
        }
        // Synthesize diff preview on demand when an untracked file is selected in Unstaged mode.
        .task(id: "untracked-diff::\(wsKey)::\(activeDiffFile?.path ?? "")::\(activeDiffFile?.lines.count ?? 0)::\(showStaged ? 1 : 0)::\(reviewScope.rawValue)") {
            guard reviewScope == .workingTree,
                  !showStaged,
                  let cwd = scope.validCwd,
                  let file = activeDiffFile,
                  file.lines.isEmpty,
                  Self.isUntrackedPath(file.path, in: review)
            else { return }
            let targetPath = file.path
            loadingUntrackedPaths.insert(targetPath)
            defer { loadingUntrackedPaths.remove(targetPath) }
            _ = await OrbitScopedGitCoordinator.fetchUntrackedDiff(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                wsKey: wsKey,
                path: targetPath
            )
        }
        // Conditional PR status check: fetches once per (hostId, cwd, branch) and ONLY polls every 30s
        // while an open PR actually has `pendingChecks > 0`!
        .task(id: "pr-status::\(scope.hostId)::\(validCwd)::\(review?.branch ?? "")::\(review?.isGitRepo == true ? 1 : 0)::\(isAppVisible ? 1 : 0)") {
            guard isAppVisible,
                  review?.isGitRepo == true,
                  !scope.hostId.isEmpty,
                  let cwd = scope.validCwd
            else { return }

            var latest = await OrbitScopedGitCoordinator.fetchPrStatus(
                store: store,
                hostId: scope.hostId,
                cwd: cwd
            )
            guard !Task.isCancelled else { return }
            scopedPrStatus = latest

            while !Task.isCancelled && OrbitReviewAdapters.isOpenPrWithPendingChecks(latest) {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, OrbitMacAppVisibilityState.shared.isVisible else { return }
                latest = await OrbitScopedGitCoordinator.fetchPrStatus(
                    store: store,
                    hostId: scope.hostId,
                    cwd: cwd
                )
                guard !Task.isCancelled else { return }
                scopedPrStatus = latest
            }
        }
        .sheet(isPresented: $showCreatePrSheet) {
            if let cwd = scope.validCwd {
                OrbitMacCreatePrSheet(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    cwd: cwd,
                    currentBranch: review?.branch,
                    onCreated: {
                        Task { @MainActor in
                            scopedPrStatus = await OrbitScopedGitCoordinator.fetchPrStatus(
                                store: store,
                                hostId: scope.hostId,
                                cwd: cwd
                            )
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $showConflictSheet) {
            if let cwd = scope.validCwd {
                OrbitMacGitConflictResolverSheet(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    cwd: cwd
                )
            }
        }
    }

    // MARK: - Row 1: Single 36pt Quiet Header ([Unstaged | Staged | Turn] + Branch + Commit + ⋯)

    @ViewBuilder
    private func paneHeaderRow(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        review: FfiGitReview?,
        unstagedCount: Int,
        stagedCount: Int,
        turnCount: Int,
        patrolReport: OrbitPatrolReport?,
        patrolRunning: Bool,
        activeDiffFile: FfiDiffFile?,
        inspectorWidth: CGFloat
    ) -> some View {
        let isCompact = inspectorWidth < 400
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

        let unstagedLabel = unstagedCount > 0 && !isCompact
            ? "\(OrbitL10n.tr("Unstaged")) \(unstagedCount)"
            : OrbitL10n.tr("Unstaged")
        let stagedLabel = stagedCount > 0 && !isCompact
            ? "\(OrbitL10n.tr("Staged")) \(stagedCount)"
            : OrbitL10n.tr("Staged")
        let turnLabel = turnCount > 0 && !isCompact
            ? "\(OrbitL10n.tr("Turn")) \(turnCount)"
            : OrbitL10n.tr("Turn")

        OrbitInspectorPaneHeader(palette: palette) {
            OrbitInspectorSegmentedControl(
                options: [
                    (value: HeaderReviewMode.unstaged, label: unstagedLabel),
                    (value: HeaderReviewMode.staged, label: stagedLabel),
                    (value: HeaderReviewMode.turn, label: turnLabel),
                ],
                selection: modeBinding,
                palette: palette
            )
        } trailing: {
            if review?.isGitRepo == true, let cwd = scope.validCwd {
                // Compact Branch Switcher Pill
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
                        if let review, review.ahead > 0 {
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

                // Compact Commit Drawer Toggle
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
                            Text(OrbitL10n.tr("Commit"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(commitDrawerExpanded ? palette.fgPrimary : palette.fgSecondary)
                        }
                        .padding(.horizontal, 7)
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

            // Quiet Overflow Menu (⋯) — zero resting Refresh icon!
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
                            let countSuffix = store.activeGitStashes.isEmpty ? "" : " (\(store.activeGitStashes.count))"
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
                            let isWorktree = store.activeAgent?.worktreeBranch?.isEmpty == false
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
                        askBtwAboutFile(file)
                    } label: {
                        Label(OrbitL10n.tr("Ask /btw about Diff"), systemImage: "bubble.left.and.text.bubble.right")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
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

    // MARK: - Row 2: Compact 32pt File Selector & Action Bar (Tauri Parity)

    @ViewBuilder
    private func compactFileSelectorBar(
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette,
        rawFiles: [FfiDiffFile],
        filteredFiles: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        viewedPaths: Set<String>,
        scopeKey: String,
        review: FfiGitReview?
    ) -> some View {
        let untrackedSet = Set((review?.changedFiles ?? []).filter { Self.isUntrackedEntry($0) }.map(\.path))
        let currentIndex = activeDiffFile.flatMap { cur in
            filteredFiles.firstIndex(where: { $0.path == cur.path })
        }

        HStack(spacing: 6) {
            // File Selector Popover Trigger
            Button {
                showFilePickerPopover.toggle()
            } label: {
                HStack(spacing: 5) {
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

                        Text("+\(file.additions)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.added)
                        Text("-\(file.deletions)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.removed)
                    }

                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgFaint)
                }
                .padding(.horizontal, 8)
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

            Spacer(minLength: 4)

            if !showAllFiles, let file = activeDiffFile {
                let isViewed = viewedPaths.contains(file.path)
                let isUntracked = untrackedSet.contains(file.path)

                // Mark Viewed toggle
                OrbitInspectorIconButton(
                    systemName: isViewed ? "checkmark.circle.fill" : "circle",
                    help: OrbitL10n.tr("Mark file as viewed"),
                    isActive: isViewed,
                    tint: isViewed ? palette.direct : nil,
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

                // Quick Stage / Unstage Action
                if reviewScope == .workingTree {
                    if showStaged {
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

                        OrbitInspectorIconButton(
                            systemName: "arrow.uturn.backward",
                            help: OrbitL10n.tr("Discard file changes"),
                            palette: palette
                        ) {
                            pendingDiscardFile = (path: file.path, isUntracked: isUntracked)
                        }
                        .disabled(isMutating)
                    }
                }

                // Open File in Viewer/Editor
                OrbitInspectorIconButton(
                    systemName: "doc.text",
                    help: OrbitL10n.tr("Open File"),
                    palette: palette
                ) {
                    store.openInspectorTab(
                        .fileViewer,
                        title: OrbitPathLogic.basename(file.path),
                        targetId: file.path
                    )
                }
            }

            // Prev / Next File Stepper
            if !showAllFiles && filteredFiles.count > 1, let idx = currentIndex {
                HStack(spacing: 1) {
                    Button {
                        let prev = OrbitDiffFindLogic.wrappedIndex(current: idx, delta: -1, total: filteredFiles.count)
                        selectedFilePath = filteredFiles[prev].path
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Previous File"))

                    Text("\(idx + 1)/\(filteredFiles.count)")
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgFaint)

                    Button {
                        let next = OrbitDiffFindLogic.wrappedIndex(current: idx, delta: 1, total: filteredFiles.count)
                        selectedFilePath = filteredFiles[next].path
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Next File"))
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(palette.drawer)
    }

    // MARK: - Main Body State Routing (Zero Premature "Not a Git repository" Flash)

    @ViewBuilder
    private func mainBodyContent(
        scope: OrbitInspectorTabScopeContext,
        review: FfiGitReview?,
        reviewPhase: OrbitLoadPhase,
        rawFiles: [FfiDiffFile],
        filteredFiles: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        wsKey: String,
        scopeKey: String,
        viewedPaths: Set<String>,
        reviewComments: [OrbitReviewCommentDraft],
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        if reviewScope == .workingTree && scope.isHomeOrInvalidCwd {
            OrbitInspectorStateView(
                kind: .empty,
                systemImage: "folder",
                title: OrbitL10n.tr("Select a workspace folder"),
                message: OrbitL10n.tr("Choose a project folder to inspect Git changes."),
                palette: palette
            )
        } else if reviewScope == .workingTree && (reviewPhase == .loading || (reviewPhase == .idle && review == nil)) {
            OrbitInspectorStateView(
                kind: .loading,
                title: OrbitL10n.tr("Loading Git changes…"),
                palette: palette
            )
        } else if reviewScope == .workingTree && review?.isGitRepo == false {
            OrbitInspectorStateView(
                kind: .empty,
                systemImage: "arrow.triangle.branch",
                title: OrbitL10n.tr("Not a Git repository"),
                message: OrbitL10n.tr("Initialize Git in this folder to review changes."),
                palette: palette
            )
        } else if filteredFiles.isEmpty && rawFiles.isEmpty {
            OrbitInspectorStateView(
                kind: .empty,
                systemImage: "checkmark.circle",
                title: reviewScope == .sessionTurns
                    ? OrbitL10n.tr("No session file changes yet")
                    : (showStaged ? OrbitL10n.tr("No staged changes") : OrbitL10n.tr("Working tree clean")),
                palette: palette
            )
        } else {
            compactFileSelectorBar(
                scope: scope,
                palette: palette,
                rawFiles: rawFiles,
                filteredFiles: filteredFiles,
                activeDiffFile: activeDiffFile,
                viewedPaths: viewedPaths,
                scopeKey: scopeKey,
                review: review
            )

            OrbitMacHairline()

            diffViewportArea(
                scope: scope,
                filteredFiles: filteredFiles,
                activeDiffFile: activeDiffFile,
                review: review,
                wsKey: wsKey,
                scopeKey: scopeKey,
                viewedPaths: viewedPaths,
                commentsByLineKey: commentsByLineKey,
                patrolFindings: patrolFindings,
                inspectorWidth: inspectorWidth,
                palette: palette
            )

            if !reviewComments.isEmpty {
                OrbitMacHairline()
                inlineCommentsBatchBar(
                    comments: reviewComments,
                    scopeKey: scopeKey,
                    palette: palette
                )
            }
        }
    }

    // MARK: - Scope State Persistence & Helpers

    private func restoreScopeState(for scopeKey: String, preferSavedSelection: Bool) {
        if let saved = store.workbench.reviewViewStateByScopeKey[scopeKey] {
            reviewScope = ReviewScope(rawValue: saved.reviewScopeRaw) ?? .workingTree
            showStaged = saved.showStaged
            wrapLines = saved.wrapLines
            showAllFiles = saved.showAllFiles
            fileFilterQuery = saved.fileFilterQuery
            selectedFilePath = saved.selectedFilePath
            collapsedFilePaths = saved.collapsedFilePaths
            commitDrawerExpanded = saved.commitDrawerExpanded
            commitMessageDraft = saved.commitMessageDraft
            amendCommit = saved.amendCommit

            if !preferSavedSelection, let target = initialSelectedPath, !target.isEmpty {
                selectedFilePath = target
                showAllFiles = false
                lastAppliedInitialPath = target
            } else if saved.selectedFilePath == nil, let target = initialSelectedPath, !target.isEmpty {
                selectedFilePath = target
                showAllFiles = false
                lastAppliedInitialPath = target
            }
        } else {
            let defaults = OrbitReviewScopeViewState()
            reviewScope = ReviewScope(rawValue: defaults.reviewScopeRaw) ?? .workingTree
            showStaged = defaults.showStaged
            wrapLines = defaults.wrapLines
            showAllFiles = defaults.showAllFiles
            fileFilterQuery = defaults.fileFilterQuery
            collapsedFilePaths = defaults.collapsedFilePaths
            commitDrawerExpanded = defaults.commitDrawerExpanded
            commitMessageDraft = defaults.commitMessageDraft
            amendCommit = defaults.amendCommit
            if let target = initialSelectedPath, !target.isEmpty {
                selectedFilePath = target
                showAllFiles = false
                lastAppliedInitialPath = target
            } else {
                selectedFilePath = nil
            }
        }
        loadedScopeKey = scopeKey
    }

    private func buildWorkingDiffs(review: FfiGitReview?, wsKey: String) -> [FfiDiffFile] {
        let base = review?.diffFiles ?? []
        guard reviewScope == .workingTree, !showStaged, let review else { return base }
        var existingPaths = Set(base.map(\.path))
        var merged = base
        for entry in review.changedFiles where Self.isUntrackedEntry(entry) {
            guard existingPaths.insert(entry.path).inserted else { continue }
            let cacheKey = "\(wsKey)::\(entry.path)"
            if let cached = store.workbench.untrackedFileDiffsByKey[cacheKey] {
                merged.append(cached)
            } else {
                merged.append(FfiDiffFile(path: entry.path, additions: 0, deletions: 0, lines: []))
            }
        }
        return merged
    }

    private func filterDiffFiles(_ rawFiles: [FfiDiffFile]) -> [FfiDiffFile] {
        let q = fileFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rawFiles }
        return rawFiles.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }

    private func askBtwAboutFile(_ file: FfiDiffFile) {
        let snippet = file.lines.prefix(60).map { prefixChar(for: $0.kind) + $0.content }.joined(separator: "\n")
        store.openSideQuestionWithContext(
            title: "/btw · \(OrbitPathLogic.basename(file.path))",
            contextSnippet: "Diff for \(file.path):\n\(snippet)"
        )
    }

    // MARK: - Conflict / Rebase Banner

    private var shouldShowConflictBar: Bool {
        if !store.activeGitConflicts.isEmpty { return true }
        if let rebase = store.workbench.activeGitRebaseStatus {
            return rebase.inProgress || rebase.mergeInProgress || rebase.cherryPickInProgress
        }
        return false
    }

    @ViewBuilder
    private func conflictAndRebaseBanner(
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette,
        inspectorWidth: CGFloat
    ) -> some View {
        let rebase = store.workbench.activeGitRebaseStatus
        let conflictCount = max(store.activeGitConflicts.count, rebase?.conflictedFiles.count ?? 0)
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
                    conflictBannerButtons(scope: scope, conflictCount: conflictCount, rebase: rebase)
                }
            }

            if isNarrow {
                HStack(spacing: 6) {
                    conflictBannerButtons(scope: scope, conflictCount: conflictCount, rebase: rebase)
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
        conflictCount: Int,
        rebase: GitRebaseStatus?
    ) -> some View {
        if conflictCount > 0 {
            Button {
                let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                    conflicts: store.activeGitConflicts,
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
                    await store.gitContinueOrAbortRebase(abort: false)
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

    // MARK: - Main Diff Viewport (ScrollViewReader + Find Bar + `[`/`]` Nav)

    @ViewBuilder
    private func diffViewportArea(
        scope: OrbitInspectorTabScopeContext,
        filteredFiles: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        review: FfiGitReview?,
        wsKey: String,
        scopeKey: String,
        viewedPaths: Set<String>,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let isSplitMode = preferences.diffLayoutMode == .split
        let visibleFiles: [FfiDiffFile] = showAllFiles
            ? filteredFiles
            : (activeDiffFile.map { [$0] } ?? [])

        let findMatches: [OrbitDiffFindMatch] = {
            guard showFindBar, !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return []
            }
            return OrbitDiffFindLogic.findMatches(
                in: visibleFiles,
                query: findQuery,
                caseSensitive: findCaseSensitive,
                rowAnchorResolver: { filePath, lineIdx in
                    if isSplitMode,
                       let file = visibleFiles.first(where: { $0.path == filePath })
                    {
                        let key = fileCacheKey(for: file, review: review)
                        if let rowId = renderCache.cachedSideBySideRowId(forKey: key, sourceLineIndex: lineIdx) {
                            return OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: filePath, rowId: rowId)
                        }
                    }
                    return OrbitDiffFindLogic.unifiedRowAnchorId(filePath: filePath, lineIndex: lineIdx)
                }
            )
        }()
        let clampedMatchIndex = findMatches.isEmpty ? 0 : min(max(activeFindMatchIndex, 0), findMatches.count - 1)
        let activeFindMatch = findMatches.indices.contains(clampedMatchIndex) ? findMatches[clampedMatchIndex] : nil
        let findMatchesByFileLine = findMatches.isEmpty ? [:] : OrbitDiffFindLogic.indexByFileAndLine(findMatches)

        ScrollViewReader { scrollProxy in
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    if showAllFiles {
                        stackedAllFilesDiffView(
                            scope: scope,
                            files: filteredFiles,
                            review: review,
                            wsKey: wsKey,
                            scopeKey: scopeKey,
                            viewedPaths: viewedPaths,
                            commentsByLineKey: commentsByLineKey,
                            patrolFindings: patrolFindings,
                            findMatchesByFileLine: findMatchesByFileLine,
                            activeFindMatchId: activeFindMatch?.id,
                            inspectorWidth: inspectorWidth,
                            palette: palette
                        )
                    } else if let file = activeDiffFile {
                        singleFileDiffView(
                            scope: scope,
                            file: file,
                            review: review,
                            wsKey: wsKey,
                            scopeKey: scopeKey,
                            commentsByLineKey: commentsByLineKey,
                            patrolFindings: patrolFindings,
                            findMatchesByFileLine: findMatchesByFileLine,
                            activeFindMatchId: activeFindMatch?.id,
                            inspectorWidth: inspectorWidth,
                            palette: palette
                        )
                    } else {
                        OrbitInspectorStateView(
                            kind: .empty,
                            systemImage: "magnifyingglass",
                            title: OrbitL10n.tr("No files match filter"),
                            palette: palette
                        )
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .onKeyPress(characters: CharacterSet(charactersIn: "[]")) { press in
                    guard press.modifiers.isEmpty,
                          !(NSApp.keyWindow?.firstResponder is NSTextView)
                    else {
                        return .ignored
                    }
                    if press.characters == "[" {
                        stepHunkOrFile(
                            delta: -1,
                            files: filteredFiles,
                            activeDiffFile: activeDiffFile,
                            review: review,
                            scrollProxy: scrollProxy
                        )
                        return .handled
                    }
                    if press.characters == "]" {
                        stepHunkOrFile(
                            delta: 1,
                            files: filteredFiles,
                            activeDiffFile: activeDiffFile,
                            review: review,
                            scrollProxy: scrollProxy
                        )
                        return .handled
                    }
                    return .ignored
                }

                if showFindBar {
                    OrbitMacDiffFindBar(
                        query: $findQuery,
                        caseSensitive: $findCaseSensitive,
                        activeIndex: clampedMatchIndex,
                        totalMatches: findMatches.count,
                        focusNonce: findFocusNonce,
                        palette: palette,
                        onStep: { delta in
                            guard !findMatches.isEmpty else { return }
                            let next = OrbitDiffFindLogic.wrappedIndex(
                                current: clampedMatchIndex,
                                delta: delta,
                                total: findMatches.count
                            )
                            activeFindMatchIndex = next
                            jumpToFindMatch(findMatches[next], scrollProxy: scrollProxy)
                        },
                        onClose: {
                            showFindBar = false
                            findQuery = ""
                            activeFindMatchIndex = 0
                        }
                    )
                    .padding(.top, 8)
                    .padding(.trailing, 10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .onChange(of: findQuery) { _, _ in
                activeFindMatchIndex = 0
                if let first = findMatches.first {
                    jumpToFindMatch(first, scrollProxy: scrollProxy)
                }
            }
            .onChange(of: findCaseSensitive) { _, _ in
                activeFindMatchIndex = 0
                if let first = findMatches.first {
                    jumpToFindMatch(first, scrollProxy: scrollProxy)
                }
            }
        }
    }

    private func jumpToFindMatch(_ match: OrbitDiffFindMatch, scrollProxy: ScrollViewProxy) {
        if showAllFiles && collapsedFilePaths.contains(match.filePath) {
            collapsedFilePaths.remove(match.filePath)
        }
        if reduceMotion {
            scrollProxy.scrollTo(match.rowAnchorId, anchor: .center)
        } else {
            withAnimation(.easeOut(duration: 0.16)) {
                scrollProxy.scrollTo(match.rowAnchorId, anchor: .center)
            }
        }
    }

    private func stepHunkOrFile(
        delta: Int,
        files: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        review: FfiGitReview?,
        scrollProxy: ScrollViewProxy
    ) {
        guard !files.isEmpty else { return }
        let isSplit = preferences.diffLayoutMode == .split

        if showAllFiles {
            var rowsByPath: [String: [OrbitSideBySideDiffRow]] = [:]
            if isSplit {
                for file in files {
                    let key = fileCacheKey(for: file, review: review)
                    if let cached = renderCache.cachedSideBySideRows(forKey: key) {
                        rowsByPath[file.path] = cached
                    }
                }
            }
            let targets = OrbitDiffNavigationLogic.buildJumpTargets(
                files: files,
                isSplitMode: isSplit,
                rowsByPath: rowsByPath
            )
            guard let nextIdx = OrbitDiffNavigationLogic.nextTargetIndex(
                current: activeJumpTargetIndex,
                delta: delta,
                count: targets.count
            ) else { return }
            activeJumpTargetIndex = nextIdx
            let target = targets[nextIdx]
            collapsedFilePaths.remove(target.filePath)
            if reduceMotion {
                scrollProxy.scrollTo(target.anchorId, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    scrollProxy.scrollTo(target.anchorId, anchor: .top)
                }
            }
        } else if let currentFile = activeDiffFile {
            var rowsByPath: [String: [OrbitSideBySideDiffRow]] = [:]
            if isSplit {
                let key = fileCacheKey(for: currentFile, review: review)
                if let cached = renderCache.cachedSideBySideRows(forKey: key) {
                    rowsByPath[currentFile.path] = cached
                }
            }
            let targets = OrbitDiffNavigationLogic.buildJumpTargets(
                files: [currentFile],
                isSplitMode: isSplit,
                rowsByPath: rowsByPath
            )
            let curIdx = activeJumpTargetIndex
            let shouldStepFile: Bool = {
                if targets.count <= 1 { return true }
                if delta > 0, let curIdx, curIdx >= targets.count - 1 { return true }
                if delta < 0, let curIdx, curIdx <= 0 { return true }
                return false
            }()
            if shouldStepFile && files.count > 1,
               let fileIdx = files.firstIndex(where: { $0.path == currentFile.path })
            {
                let nextFileIdx = OrbitDiffFindLogic.wrappedIndex(current: fileIdx, delta: delta, total: files.count)
                selectedFilePath = files[nextFileIdx].path
                activeJumpTargetIndex = 0
                return
            }
            guard let nextIdx = OrbitDiffNavigationLogic.nextTargetIndex(
                current: curIdx,
                delta: delta,
                count: targets.count
            ) else { return }
            activeJumpTargetIndex = nextIdx
            let target = targets[nextIdx]
            if reduceMotion {
                scrollProxy.scrollTo(target.anchorId, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    scrollProxy.scrollTo(target.anchorId, anchor: .top)
                }
            }
        }
    }

    // MARK: - Single File & Stacked All-Files Diff Views (Zero Trackpad Scroll Hijack)

    private static func isUntrackedEntry(_ entry: FfiGitFileEntry) -> Bool {
        entry.untracked || entry.status == "??" || entry.status.lowercased() == "untracked"
    }

    private static func isUntrackedPath(_ path: String, in review: FfiGitReview?) -> Bool {
        (review?.changedFiles ?? []).contains { $0.path == path && isUntrackedEntry($0) }
    }

    private func fileCacheKey(for file: FfiDiffFile, review: FfiGitReview?) -> String {
        let rev = review?.diffRevision ?? 0
        return "\(review?.hostId ?? "")::\(review?.cwd ?? "")::\(file.path)::\(rev)::\(file.lines.count)::\(file.additions)::\(file.deletions)::\(showStaged ? 1 : 0)::\(reviewScope.rawValue)"
    }

    private func fileTextCacheKey(for file: FfiDiffFile, wsKey: String, review: FfiGitReview?) -> String {
        "\(wsKey)::\(file.path)::\(review?.diffRevision ?? 0)"
    }

    @ViewBuilder
    private func singleFileDiffView(
        scope: OrbitInspectorTabScopeContext,
        file: FfiDiffFile,
        review: FfiGitReview?,
        wsKey: String,
        scopeKey: String,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let cacheKey = fileCacheKey(for: file, review: review)
        let isSplit = preferences.diffLayoutMode == .split
        let columnWidth = max(200, floor((inspectorWidth - 1) / 2))
        let maxOverflow = computeMaxSideBySideOverflow(
            file: file,
            cacheKey: cacheKey,
            columnWidth: columnWidth
        )
        let needsOuterHorizontalScroll: Bool = {
            if !isSplit { return !wrapLines }
            return inspectorWidth < (columnWidth * 2 + 1)
        }()

        VStack(spacing: 0) {
            ScrollView(needsOuterHorizontalScroll ? [.vertical, .horizontal] : [.vertical]) {
                if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
                    untrackedPlaceholderRow(scope: scope, wsKey: wsKey, file: file, palette: palette)
                } else if !isSplit {
                    unifiedDiffBody(
                        scope: scope,
                        file: file,
                        review: review,
                        wsKey: wsKey,
                        cacheKey: cacheKey,
                        identityKey: cacheKey,
                        scopeKey: scopeKey,
                        commentsByLineKey: commentsByLineKey,
                        patrolFindings: patrolFindings,
                        findMatchesByFileLine: findMatchesByFileLine,
                        activeFindMatchId: activeFindMatchId,
                        palette: palette
                    )
                } else {
                    sideBySideDiffBody(
                        scope: scope,
                        file: file,
                        review: review,
                        wsKey: wsKey,
                        cacheKey: cacheKey,
                        identityKey: "sbs::\(cacheKey)",
                        scopeKey: scopeKey,
                        commentsByLineKey: commentsByLineKey,
                        patrolFindings: patrolFindings,
                        findMatchesByFileLine: findMatchesByFileLine,
                        activeFindMatchId: activeFindMatchId,
                        columnWidth: columnWidth,
                        horizontalOffset: wrapLines ? 0 : min(maxOverflow, max(0, sbsHorizontalOffset)),
                        palette: palette
                    )
                }
            }
            .background(palette.code)

            if isSplit && !wrapLines && maxOverflow > 0 {
                OrbitMacHairline()
                sideBySideHorizontalScrollbar(
                    offset: $sbsHorizontalOffset,
                    maxOverflow: maxOverflow,
                    viewportWidth: columnWidth,
                    palette: palette
                )
            }
        }
    }

    @ViewBuilder
    private func stackedAllFilesDiffView(
        scope: OrbitInspectorTabScopeContext,
        files: [FfiDiffFile],
        review: FfiGitReview?,
        wsKey: String,
        scopeKey: String,
        viewedPaths: Set<String>,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let isSplit = preferences.diffLayoutMode == .split
        let columnWidth = max(200, floor((inspectorWidth - 1) / 2))
        let maxOverflow: CGFloat = {
            guard isSplit && !wrapLines else { return 0 }
            var largest: CGFloat = 0
            for file in files where !collapsedFilePaths.contains(file.path) {
                let key = fileCacheKey(for: file, review: review)
                largest = max(largest, computeMaxSideBySideOverflow(file: file, cacheKey: key, columnWidth: columnWidth))
            }
            return largest
        }()
        let needsOuterHorizontalScroll: Bool = {
            if !isSplit { return !wrapLines }
            return inspectorWidth < (columnWidth * 2 + 1)
        }()

        VStack(spacing: 0) {
            ScrollView(needsOuterHorizontalScroll ? [.vertical, .horizontal] : [.vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(files, id: \.path) { file in
                        let isCollapsed = collapsedFilePaths.contains(file.path)
                        stackedFileSectionHeader(
                            scope: scope,
                            file: file,
                            review: review,
                            scopeKey: scopeKey,
                            isViewed: viewedPaths.contains(file.path),
                            isCollapsed: isCollapsed,
                            palette: palette
                        )
                        .id(OrbitDiffFindLogic.fileHeaderAnchorId(filePath: file.path))

                        OrbitMacHairline()

                        if !isCollapsed {
                            let cacheKey = fileCacheKey(for: file, review: review)
                            if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
                                untrackedPlaceholderRow(scope: scope, wsKey: wsKey, file: file, palette: palette)
                            } else if !isSplit {
                                unifiedDiffBody(
                                    scope: scope,
                                    file: file,
                                    review: review,
                                    wsKey: wsKey,
                                    cacheKey: cacheKey,
                                    identityKey: "all::\(cacheKey)",
                                    scopeKey: scopeKey,
                                    commentsByLineKey: commentsByLineKey,
                                    patrolFindings: patrolFindings,
                                    findMatchesByFileLine: findMatchesByFileLine,
                                    activeFindMatchId: activeFindMatchId,
                                    palette: palette
                                )
                            } else {
                                sideBySideDiffBody(
                                    scope: scope,
                                    file: file,
                                    review: review,
                                    wsKey: wsKey,
                                    cacheKey: cacheKey,
                                    identityKey: "all-sbs::\(cacheKey)",
                                    scopeKey: scopeKey,
                                    commentsByLineKey: commentsByLineKey,
                                    patrolFindings: patrolFindings,
                                    findMatchesByFileLine: findMatchesByFileLine,
                                    activeFindMatchId: activeFindMatchId,
                                    columnWidth: columnWidth,
                                    horizontalOffset: wrapLines ? 0 : min(maxOverflow, max(0, sbsHorizontalOffset)),
                                    palette: palette
                                )
                            }
                            OrbitMacHairline()
                        }
                    }
                }
            }
            .background(palette.code)

            if isSplit && !wrapLines && maxOverflow > 0 {
                OrbitMacHairline()
                sideBySideHorizontalScrollbar(
                    offset: $sbsHorizontalOffset,
                    maxOverflow: maxOverflow,
                    viewportWidth: columnWidth,
                    palette: palette
                )
            }
        }
    }

    @ViewBuilder
    private func stackedFileSectionHeader(
        scope: OrbitInspectorTabScopeContext,
        file: FfiDiffFile,
        review: FfiGitReview?,
        scopeKey: String,
        isViewed: Bool,
        isCollapsed: Bool,
        palette: OrbitPalette
    ) -> some View {
        let isUntracked = Self.isUntrackedPath(file.path, in: review)

        HStack(spacing: 6) {
            Button {
                if isCollapsed {
                    collapsedFilePaths.remove(file.path)
                } else {
                    collapsedFilePaths.insert(file.path)
                }
            } label: {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)

            Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)

            Text(OrbitPathLogic.shortPath(file.path))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Text("+\(file.additions)")
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(palette.added)
            Text("-\(file.deletions)")
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(palette.removed)

            Spacer(minLength: 4)

            OrbitInspectorIconButton(
                systemName: isViewed ? "checkmark.circle.fill" : "circle",
                help: OrbitL10n.tr("Mark file as viewed"),
                isActive: isViewed,
                tint: isViewed ? palette.direct : nil,
                palette: palette
            ) {
                var set = store.workbench.viewedDiffPathsByScopeKey[scopeKey] ?? []
                if isViewed {
                    set.remove(file.path)
                } else {
                    set.insert(file.path)
                    collapsedFilePaths.insert(file.path)
                }
                store.workbench.viewedDiffPathsByScopeKey[scopeKey] = set
            }

            if reviewScope == .workingTree {
                if showStaged {
                    Button(OrbitL10n.tr("Unstage")) {
                        unstagePaths(scope: scope, paths: [file.path])
                    }
                    .controlSize(.mini)
                    .disabled(isMutating)
                } else {
                    Button(OrbitL10n.tr("Stage")) {
                        stagePaths(scope: scope, paths: [file.path])
                    }
                    .controlSize(.mini)
                    .disabled(isMutating)

                    OrbitInspectorIconButton(
                        systemName: "arrow.uturn.backward",
                        help: OrbitL10n.tr("Discard file changes"),
                        palette: palette
                    ) {
                        pendingDiscardFile = (path: file.path, isUntracked: isUntracked)
                    }
                    .disabled(isMutating)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(palette.elevated)
    }

    @ViewBuilder
    private func untrackedPlaceholderRow(
        scope: OrbitInspectorTabScopeContext,
        wsKey: String,
        file: FfiDiffFile,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 8) {
            if loadingUntrackedPaths.contains(file.path) {
                ProgressView().controlSize(.small)
                Text(OrbitL10n.tr("Loading untracked file preview…"))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
            } else {
                Text(OrbitL10n.tr("Untracked file has no text diff preview (empty or binary)."))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
                if let cwd = scope.validCwd {
                    Button(OrbitL10n.tr("Retry")) {
                        let targetPath = file.path
                        loadingUntrackedPaths.insert(targetPath)
                        Task { @MainActor in
                            defer { loadingUntrackedPaths.remove(targetPath) }
                            _ = await OrbitScopedGitCoordinator.fetchUntrackedDiff(
                                store: store,
                                hostId: scope.hostId,
                                cwd: cwd,
                                wsKey: wsKey,
                                path: targetPath
                            )
                        }
                    }
                    .controlSize(.mini)
                }
            }
        }
        .padding(14)
    }

    private func computeMaxSideBySideOverflow(
        file: FfiDiffFile,
        cacheKey: String,
        columnWidth: CGFloat
    ) -> CGFloat {
        let _ = renderCacheRevision
        let maxChars = renderCache.cachedMaxLineChars(forKey: cacheKey)
            ?? file.lines.prefix(200).reduce(0) { max($0, $1.content.count) }
        let charAdvance = max(6.8, diffCodeFontSize * 0.62)
        let gutterReserve: CGFloat = 64
        let codeViewport = max(120, columnWidth - gutterReserve)
        let estimatedWidth = CGFloat(maxChars) * charAdvance + 48
        return max(0, (estimatedWidth - codeViewport).rounded(.up))
    }

    @ViewBuilder
    private func sideBySideHorizontalScrollbar(
        offset: Binding<CGFloat>,
        maxOverflow: CGFloat,
        viewportWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        GeometryReader { geo in
            let trackWidth = max(40, geo.size.width - 16)
            let totalSpan = max(viewportWidth, viewportWidth + maxOverflow)
            let thumbWidth = max(32, trackWidth * (viewportWidth / totalSpan))
            let travel = max(1, trackWidth - thumbWidth)
            let fraction = maxOverflow > 0 ? min(1, max(0, offset.wrappedValue / maxOverflow)) : 0
            let thumbX = travel * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.subtleFill)
                    .frame(width: trackWidth, height: 6)

                Capsule()
                    .fill(palette.borderStrong)
                    .frame(width: thumbWidth, height: 6)
                    .offset(x: thumbX)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let localX = min(max(0, value.location.x - 8 - thumbWidth / 2), travel)
                        offset.wrappedValue = (localX / travel) * maxOverflow
                    }
            )
        }
        .frame(height: 16)
        .background(palette.drawer)
    }

    // MARK: - Cache Pre-computation & Context Gaps

    private func ensureDiffArtifactsCached(for lines: [FfiDiffLine], cacheKey: String, includeSideBySide: Bool) async {
        let needsHunks = renderCache.cachedHunks(forKey: cacheKey) == nil
        let needsIntraline = renderCache.cachedIntralineSpans(forKey: cacheKey) == nil
        let needsSbs = includeSideBySide && renderCache.cachedSideBySideRows(forKey: cacheKey) == nil
        let needsMaxChars = renderCache.cachedMaxLineChars(forKey: cacheKey) == nil
        guard needsHunks || needsIntraline || needsSbs || needsMaxChars else { return }

        if lines.count <= 1_000 {
            if needsHunks {
                let parsed = OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
                renderCache.storeHunks(parsed, forKey: cacheKey)
            }
            if needsIntraline {
                renderCache.storeIntralineSpans(OrbitDiffIntralineLogic.pairIntralineSpans(for: lines), forKey: cacheKey)
            }
            if needsSbs {
                renderCache.storeSideBySideRows(OrbitSideBySideDiffBuilder.buildRows(from: lines), forKey: cacheKey)
            }
            if needsMaxChars {
                let maxChars = lines.reduce(0) { max($0, $1.content.count) }
                renderCache.storeMaxLineChars(maxChars, forKey: cacheKey)
            }
            renderCacheRevision &+= 1
        } else {
            let worker = Task.detached(priority: .userInitiated) {
                let parsedHunks: [OrbitDiffHunk]? = needsHunks
                    ? OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
                    : nil
                let intraline: [Int: [OrbitDiffIntralineSpan]]? = needsIntraline
                    ? OrbitDiffIntralineLogic.pairIntralineSpans(for: lines)
                    : nil
                let sbsRows: [OrbitSideBySideDiffRow]? = needsSbs
                    ? OrbitSideBySideDiffBuilder.buildRows(from: lines)
                    : nil
                let maxChars: Int? = needsMaxChars
                    ? lines.reduce(0) { max($0, $1.content.count) }
                    : nil
                return (parsedHunks, intraline, sbsRows, maxChars)
            }
            let (parsedHunks, intraline, sbsRows, maxChars) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            if let parsedHunks { renderCache.storeHunks(parsedHunks, forKey: cacheKey) }
            if let intraline { renderCache.storeIntralineSpans(intraline, forKey: cacheKey) }
            if let sbsRows { renderCache.storeSideBySideRows(sbsRows, forKey: cacheKey) }
            if let maxChars { renderCache.storeMaxLineChars(maxChars, forKey: cacheKey) }
            renderCacheRevision &+= 1
        }
    }

    private func expandContextGap(
        scope: OrbitInspectorTabScopeContext,
        gap: OrbitDiffContextGap,
        gapId: String,
        file: FfiDiffFile,
        wsKey: String,
        review: FfiGitReview?,
        showAll: Bool
    ) {
        let currentRevealed = expandedGapLinesById[gapId] ?? 0
        let targetRevealed = showAll
            ? gap.totalHiddenLines
            : min(gap.totalHiddenLines, currentRevealed + 20)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)

        if renderCache.cachedWorkspaceFileLines(forKey: textKey) != nil {
            expandedGapLinesById[gapId] = targetRevealed
            return
        }

        guard let cwd = scope.validCwd, !loadingGapIds.contains(gapId) else { return }
        loadingGapIds.insert(gapId)
        Task { @MainActor in
            defer { loadingGapIds.remove(gapId) }
            guard let text = await OrbitScopedGitCoordinator.readWorkspaceFileText(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                path: file.path
            ), !text.isEmpty else {
                store.showToast(OrbitL10n.tr("Full file context unavailable"), style: .info)
                return
            }
            let splitLines = OrbitDiffContextGapLogic.splitWorkspaceFileLines(text)
            renderCache.storeWorkspaceFileLines(splitLines, forKey: textKey)
            expandedGapLinesById[gapId] = targetRevealed
            renderCacheRevision &+= 1
        }
    }

    @ViewBuilder
    private func contextGapExpansionBar(
        scope: OrbitInspectorTabScopeContext,
        gap: OrbitDiffContextGap,
        gapId: String,
        remainingHidden: Int,
        file: FfiDiffFile,
        wsKey: String,
        review: FfiGitReview?,
        palette: OrbitPalette
    ) -> some View {
        let isLoading = loadingGapIds.contains(gapId)

        HStack(spacing: 8) {
            if isLoading {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }

            if remainingHidden > 20 {
                Button {
                    expandContextGap(scope: scope, gap: gap, gapId: gapId, file: file, wsKey: wsKey, review: review, showAll: false)
                } label: {
                    Text(OrbitL10n.tr("Expand 20 lines"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                }
                .buttonStyle(.plain)
                .disabled(isLoading)

                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgFaint)
            }

            Button {
                expandContextGap(scope: scope, gap: gap, gapId: gapId, file: file, wsKey: wsKey, review: review, showAll: true)
            } label: {
                Text(OrbitL10n.fmt("Show all %d hidden lines", remainingHidden))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .disabled(isLoading)

            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(palette.drawer.opacity(0.85))
    }

    // MARK: - Unified & Side-by-Side Diff Bodies

    @ViewBuilder
    private func unifiedDiffBody(
        scope: OrbitInspectorTabScopeContext,
        file: FfiDiffFile,
        review: FfiGitReview?,
        wsKey: String,
        cacheKey: String,
        identityKey: String,
        scopeKey: String,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        palette: OrbitPalette
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: cacheKey) ?? [:]
        let gapsByHeaderIndex = renderCache.cachedGaps(forKey: cacheKey)
        let intralineByLineIndex = renderCache.cachedIntralineSpans(forKey: cacheKey) ?? [:]
        let patrolByLineIndex = OrbitDiffInlineIndexing.indexPatrolFindingsByLineIndex(patrolFindings, for: file)
        let fileExt = (file.path as NSString).pathExtension
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)
        let fullFileLines = renderCache.cachedWorkspaceFileLines(forKey: textKey) ?? []
        let codeSize = diffCodeFontSize

        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(file.lines.indices, id: \.self) { idx in
                if file.lines.indices.contains(idx) {
                    let line = file.lines[idx]
                    if line.kind == .hunkHeader {
                        if !isUntracked, let gap = gapsByHeaderIndex[idx] {
                            let gapId = "\(cacheKey)::gap::\(gap.hunkIndex)"
                            let revealedCount = expandedGapLinesById[gapId] ?? 0
                            let remaining = max(0, gap.totalHiddenLines - revealedCount)
                            let revealedLines = OrbitDiffContextGapLogic.sliceRevealedLines(
                                gap: gap,
                                revealedCount: revealedCount,
                                fullFileLines: fullFileLines
                            )

                            if gap.isLeadingGap && remaining > 0 {
                                contextGapExpansionBar(
                                    scope: scope,
                                    gap: gap,
                                    gapId: gapId,
                                    remainingHidden: remaining,
                                    file: file,
                                    wsKey: wsKey,
                                    review: review,
                                    palette: palette
                                )
                            }

                            ForEach(Array(revealedLines.enumerated()), id: \.offset) { rOffset, ctxLine in
                                let syntheticIdx = -(gap.hunkIndex * 100_000 + rOffset + 1)
                                let styled = renderCache.styledAttributedLine(
                                    fileCacheKey: "\(cacheKey)::ctx::\(gap.hunkIndex)",
                                    lineIndex: rOffset,
                                    line: ctxLine,
                                    fileExtension: fileExt,
                                    prefix: " ",
                                    intralineSpans: [],
                                    findMatches: [],
                                    activeFindMatchId: nil,
                                    codeFontSize: codeSize,
                                    palette: palette
                                )
                                OrbitUnifiedDiffLineRow(
                                    filePath: file.path,
                                    lineIndex: syntheticIdx,
                                    line: ctxLine,
                                    prefix: " ",
                                    attributedContent: styled,
                                    codeFontSize: codeSize,
                                    wrapLines: wrapLines,
                                    isSelectedForComment: false,
                                    isActiveFindMatch: false,
                                    hasFindMatch: false,
                                    isExpandedContext: true,
                                    palette: palette,
                                    onAction: { action in
                                        handleRowAction(action, file: file)
                                    }
                                )
                                .equatable()
                            }

                            if !gap.isLeadingGap && remaining > 0 {
                                contextGapExpansionBar(
                                    scope: scope,
                                    gap: gap,
                                    gapId: gapId,
                                    remainingHidden: remaining,
                                    file: file,
                                    wsKey: wsKey,
                                    review: review,
                                    palette: palette
                                )
                            }
                        }

                        if let hunk = hunksByHeaderIndex[idx] {
                            hunkHeaderRow(
                                scope: scope,
                                filePath: file.path,
                                hunk: hunk,
                                headerText: line.content,
                                palette: palette
                            )
                            .id(OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx))
                        } else {
                            Text(line.content)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.subtleFill.opacity(0.55))
                                .id(OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx))
                        }
                    } else {
                        let lineSide: OrbitDiffSide = line.kind == .removed ? .old : .new
                        let lineNum: Int? = (lineSide == .old ? line.oldLine : line.newLine).map(Int.init)
                        let matchingComments: [OrbitReviewCommentDraft] = {
                            guard let lineNum else { return [] }
                            let key = OrbitDiffInlineIndexing.commentLineKey(
                                path: file.path,
                                side: lineSide,
                                lineNumber: lineNum
                            )
                            return commentsByLineKey[key] ?? []
                        }()
                        let linePatrolFindings = patrolByLineIndex[idx] ?? []
                        let isSelectedForComment = activeCommentAnchor?.contains(
                            path: file.path,
                            side: lineSide,
                            lineIndex: idx
                        ) == true
                        let isCommentEditorOpen = activeCommentAnchor?.path == file.path
                            && activeCommentAnchor?.side == lineSide
                            && activeCommentAnchor?.maxLineIndex == idx

                        let lineMatches = findMatchesByFileLine["\(file.path)::\(idx)"] ?? []
                        let isActiveMatchRow = activeFindMatchId != nil
                            && lineMatches.contains(where: { $0.id == activeFindMatchId })

                        let styled = renderCache.styledAttributedLine(
                            fileCacheKey: cacheKey,
                            lineIndex: idx,
                            line: line,
                            fileExtension: fileExt,
                            prefix: prefixChar(for: line.kind),
                            intralineSpans: intralineByLineIndex[idx] ?? [],
                            findMatches: lineMatches,
                            activeFindMatchId: activeFindMatchId,
                            codeFontSize: codeSize,
                            palette: palette
                        )

                        OrbitUnifiedDiffLineRow(
                            filePath: file.path,
                            lineIndex: idx,
                            line: line,
                            prefix: prefixChar(for: line.kind),
                            attributedContent: styled,
                            codeFontSize: codeSize,
                            wrapLines: wrapLines,
                            isSelectedForComment: isSelectedForComment,
                            isActiveFindMatch: isActiveMatchRow,
                            hasFindMatch: !lineMatches.isEmpty,
                            isExpandedContext: false,
                            palette: palette,
                            onAction: { action in
                                handleRowAction(action, file: file)
                            }
                        )
                        .equatable()
                        .id(OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx))

                        ForEach(linePatrolFindings) { finding in
                            inlinePatrolFindingRow(finding: finding, palette: palette)
                        }

                        ForEach(matchingComments) { comment in
                            inlineSavedCommentRow(comment: comment, scopeKey: scopeKey, palette: palette)
                        }

                        if isCommentEditorOpen, let anchor = activeCommentAnchor {
                            inlineCommentEditorRow(anchor: anchor, scopeKey: scopeKey, palette: palette)
                        }
                    }
                }
            }
        }
        .id(identityKey)
        .padding(.vertical, 6)
        .task(id: "uni::\(cacheKey)") {
            await ensureDiffArtifactsCached(for: file.lines, cacheKey: cacheKey, includeSideBySide: false)
        }
    }

    @ViewBuilder
    private func sideBySideDiffBody(
        scope: OrbitInspectorTabScopeContext,
        file: FfiDiffFile,
        review: FfiGitReview?,
        wsKey: String,
        cacheKey key: String,
        identityKey: String,
        scopeKey: String,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        columnWidth: CGFloat,
        horizontalOffset: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: key) ?? [:]
        let gapsByHeaderIndex = renderCache.cachedGaps(forKey: key)
        let intralineByLineIndex = renderCache.cachedIntralineSpans(forKey: key) ?? [:]
        let cachedRows = renderCache.cachedSideBySideRows(forKey: key)
        let patrolByLineIndex = OrbitDiffInlineIndexing.indexPatrolFindingsByLineIndex(patrolFindings, for: file)
        let fileExt = (file.path as NSString).pathExtension
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)
        let fullFileLines = renderCache.cachedWorkspaceFileLines(forKey: textKey) ?? []
        let codeSize = diffCodeFontSize
        let totalRowWidth = columnWidth * 2 + 1

        Group {
            if cachedRows == nil && !file.lines.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Formatting side-by-side diff…"))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(16)
                .frame(width: totalRowWidth, alignment: .leading)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(cachedRows ?? []) { row in
                        if row.isHunkHeader {
                            if !isUntracked, let gap = gapsByHeaderIndex[row.sourceLineIndex] {
                                let gapId = "\(key)::gap::\(gap.hunkIndex)"
                                let revealedCount = expandedGapLinesById[gapId] ?? 0
                                let remaining = max(0, gap.totalHiddenLines - revealedCount)
                                let revealedLines = OrbitDiffContextGapLogic.sliceRevealedLines(
                                    gap: gap,
                                    revealedCount: revealedCount,
                                    fullFileLines: fullFileLines
                                )

                                if gap.isLeadingGap && remaining > 0 {
                                    contextGapExpansionBar(
                                        scope: scope,
                                        gap: gap,
                                        gapId: gapId,
                                        remainingHidden: remaining,
                                        file: file,
                                        wsKey: wsKey,
                                        review: review,
                                        palette: palette
                                    )
                                    .frame(width: totalRowWidth, alignment: .leading)
                                }

                                ForEach(Array(revealedLines.enumerated()), id: \.offset) { rOffset, ctxLine in
                                    let ctxRow = OrbitSideBySideDiffRow(
                                        id: -(gap.hunkIndex * 100_000 + rOffset + 1),
                                        leftLine: ctxLine,
                                        rightLine: ctxLine,
                                        sourceLineIndex: -(gap.hunkIndex * 100_000 + rOffset + 1),
                                        leftSourceIndex: nil,
                                        rightSourceIndex: nil
                                    )
                                    let styled = renderCache.styledAttributedLine(
                                        fileCacheKey: "\(key)::sbs-ctx::\(gap.hunkIndex)",
                                        lineIndex: rOffset,
                                        line: ctxLine,
                                        fileExtension: fileExt,
                                        prefix: "",
                                        intralineSpans: [],
                                        findMatches: [],
                                        activeFindMatchId: nil,
                                        codeFontSize: codeSize,
                                        palette: palette
                                    )
                                    OrbitSideBySideDiffLineRow(
                                        filePath: file.path,
                                        row: ctxRow,
                                        leftAttributed: styled,
                                        rightAttributed: styled,
                                        columnWidth: columnWidth,
                                        horizontalOffset: horizontalOffset,
                                        codeFontSize: codeSize,
                                        wrapLines: wrapLines,
                                        isLeftSelectedForComment: false,
                                        isRightSelectedForComment: false,
                                        isLeftActiveFindMatch: false,
                                        isRightActiveFindMatch: false,
                                        isExpandedContext: true,
                                        palette: palette,
                                        onAction: { action in
                                            handleRowAction(action, file: file)
                                        }
                                    )
                                    .equatable()
                                }

                                if !gap.isLeadingGap && remaining > 0 {
                                    contextGapExpansionBar(
                                        scope: scope,
                                        gap: gap,
                                        gapId: gapId,
                                        remainingHidden: remaining,
                                        file: file,
                                        wsKey: wsKey,
                                        review: review,
                                        palette: palette
                                    )
                                    .frame(width: totalRowWidth, alignment: .leading)
                                }
                            }

                            if let header = row.headerText,
                               let hunk = hunksByHeaderIndex[row.sourceLineIndex]
                            {
                                hunkHeaderRow(
                                    scope: scope,
                                    filePath: file.path,
                                    hunk: hunk,
                                    headerText: header,
                                    palette: palette
                                )
                                .frame(width: totalRowWidth, alignment: .leading)
                                .id(OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: row.id))
                            } else {
                                Text(row.headerText ?? "")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .frame(width: totalRowWidth, alignment: .leading)
                                    .background(palette.subtleFill.opacity(0.55))
                                    .id(OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: row.id))
                            }
                        } else {
                            let leftIdx = row.leftSourceIndex
                            let rightIdx = row.rightSourceIndex

                            let leftMatches = leftIdx.flatMap { findMatchesByFileLine["\(file.path)::\($0)"] } ?? []
                            let rightMatches = rightIdx.flatMap { findMatchesByFileLine["\(file.path)::\($0)"] } ?? []
                            let isLeftActiveFind = activeFindMatchId != nil
                                && leftMatches.contains(where: { $0.id == activeFindMatchId })
                            let isRightActiveFind = activeFindMatchId != nil
                                && rightMatches.contains(where: { $0.id == activeFindMatchId })

                            let leftStyled: AttributedString? = row.leftLine.map { lLine in
                                renderCache.styledAttributedLine(
                                    fileCacheKey: key,
                                    lineIndex: leftIdx ?? row.id,
                                    line: lLine,
                                    fileExtension: fileExt,
                                    prefix: "",
                                    intralineSpans: leftIdx.flatMap { intralineByLineIndex[$0] } ?? [],
                                    findMatches: leftMatches,
                                    activeFindMatchId: activeFindMatchId,
                                    codeFontSize: codeSize,
                                    palette: palette
                                )
                            }
                            let rightStyled: AttributedString? = row.rightLine.map { rLine in
                                renderCache.styledAttributedLine(
                                    fileCacheKey: key,
                                    lineIndex: rightIdx ?? row.id,
                                    line: rLine,
                                    fileExtension: fileExt,
                                    prefix: "",
                                    intralineSpans: rightIdx.flatMap { intralineByLineIndex[$0] } ?? [],
                                    findMatches: rightMatches,
                                    activeFindMatchId: activeFindMatchId,
                                    codeFontSize: codeSize,
                                    palette: palette
                                )
                            }

                            let isLeftSelected = leftIdx.map {
                                activeCommentAnchor?.contains(path: file.path, side: .old, lineIndex: $0) == true
                            } ?? false
                            let isRightSelected = rightIdx.map {
                                activeCommentAnchor?.contains(path: file.path, side: .new, lineIndex: $0) == true
                            } ?? false

                            let rowComments = collectSideBySideRowComments(
                                filePath: file.path,
                                row: row,
                                commentsByLineKey: commentsByLineKey
                            )
                            let rowPatrolFindings = collectSideBySidePatrolFindings(
                                leftIdx: leftIdx,
                                rightIdx: rightIdx,
                                patrolByLineIndex: patrolByLineIndex
                            )
                            let isCommentEditorOpen: Bool = {
                                guard let anchor = activeCommentAnchor, anchor.path == file.path else { return false }
                                if anchor.side == .old, let lIdx = leftIdx, anchor.maxLineIndex == lIdx {
                                    return true
                                }
                                if anchor.side == .new, let rIdx = rightIdx, anchor.maxLineIndex == rIdx {
                                    return true
                                }
                                return false
                            }()

                            OrbitSideBySideDiffLineRow(
                                filePath: file.path,
                                row: row,
                                leftAttributed: leftStyled,
                                rightAttributed: rightStyled,
                                columnWidth: columnWidth,
                                horizontalOffset: horizontalOffset,
                                codeFontSize: codeSize,
                                wrapLines: wrapLines,
                                isLeftSelectedForComment: isLeftSelected,
                                isRightSelectedForComment: isRightSelected,
                                isLeftActiveFindMatch: isLeftActiveFind,
                                isRightActiveFindMatch: isRightActiveFind,
                                isExpandedContext: false,
                                palette: palette,
                                onAction: { action in
                                    handleRowAction(action, file: file)
                                }
                            )
                            .equatable()
                            .id(OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: row.id))

                            ForEach(rowPatrolFindings) { finding in
                                inlinePatrolFindingRow(finding: finding, palette: palette)
                                    .frame(width: totalRowWidth, alignment: .leading)
                            }

                            ForEach(rowComments) { comment in
                                inlineSavedCommentRow(comment: comment, scopeKey: scopeKey, palette: palette)
                                    .frame(width: totalRowWidth, alignment: .leading)
                            }

                            if isCommentEditorOpen, let anchor = activeCommentAnchor {
                                inlineCommentEditorRow(anchor: anchor, scopeKey: scopeKey, palette: palette)
                                    .frame(width: totalRowWidth, alignment: .leading)
                            }
                        }
                    }
                }
                .id(identityKey)
                .padding(.vertical, 6)
            }
        }
        .task(id: "sbs::\(key)") {
            await ensureDiffArtifactsCached(for: file.lines, cacheKey: key, includeSideBySide: true)
        }
    }

    private func collectSideBySideRowComments(
        filePath: String,
        row: OrbitSideBySideDiffRow,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]]
    ) -> [OrbitReviewCommentDraft] {
        var result: [OrbitReviewCommentDraft] = []
        var seen: Set<String> = []
        if let oldNum = row.leftLine?.oldLine.map(Int.init) {
            let key = OrbitDiffInlineIndexing.commentLineKey(path: filePath, side: .old, lineNumber: oldNum)
            for item in commentsByLineKey[key] ?? [] where seen.insert(item.id).inserted {
                result.append(item)
            }
        }
        if let newNum = row.rightLine?.newLine.map(Int.init) {
            let key = OrbitDiffInlineIndexing.commentLineKey(path: filePath, side: .new, lineNumber: newNum)
            for item in commentsByLineKey[key] ?? [] where seen.insert(item.id).inserted {
                result.append(item)
            }
        }
        return result
    }

    private func collectSideBySidePatrolFindings(
        leftIdx: Int?,
        rightIdx: Int?,
        patrolByLineIndex: [Int: [OrbitPatrolFinding]]
    ) -> [OrbitPatrolFinding] {
        var result: [OrbitPatrolFinding] = []
        var seen: Set<String> = []
        if let rIdx = rightIdx {
            for f in patrolByLineIndex[rIdx] ?? [] where seen.insert(f.id).inserted {
                result.append(f)
            }
        }
        if let lIdx = leftIdx, lIdx != rightIdx {
            for f in patrolByLineIndex[lIdx] ?? [] where seen.insert(f.id).inserted {
                result.append(f)
            }
        }
        return result
    }

    private func handleRowAction(_ action: OrbitDiffRowAction, file: FfiDiffFile) {
        switch action {
        case let .comment(filePath, lineIndex, side, lineNumber, isShift):
            let previous = activeCommentAnchor
            let nextAnchor = OrbitDiffCommentRangeLogic.selectLine(
                existing: previous,
                filePath: filePath,
                lines: file.lines,
                lineIndex: lineIndex,
                side: side,
                lineNumber: lineNumber,
                isShiftHeld: isShift
            )
            let isExtending = isShift && previous?.path == filePath && previous?.side == side
            activeCommentAnchor = nextAnchor
            if !isExtending {
                inlineCommentDraftText = ""
            }

        case let .quote(filePath, lineNumber, prefix, content):
            let rangeStr = lineNumber.map { "L\($0)" } ?? ""
            store.attachDiffQuoteToComposer(
                path: filePath,
                lineRange: rangeStr,
                snippet: prefix + content
            )

        case let .askBtw(filePath, lineNumber, prefix, content):
            let loc = lineNumber.map { "\(filePath):L\($0)" } ?? filePath
            store.openSideQuestionWithContext(
                title: "/btw · \(OrbitPathLogic.basename(filePath))",
                contextSnippet: "\(loc)\n\(prefix)\(content)"
            )
        }
    }

    // MARK: - Hunk Header, Inline Patrol & Inline Comments

    @ViewBuilder
    private func hunkHeaderRow(
        scope: OrbitInspectorTabScopeContext,
        filePath: String,
        hunk: OrbitDiffHunk,
        headerText: String,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 6) {
            Text(headerText)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if reviewScope == .workingTree && !hunk.truncated {
                if showStaged {
                    Button {
                        applyHunk(scope: scope, filePath: filePath, hunk: hunk, reverse: true, cached: true)
                    } label: {
                        Text(OrbitL10n.tr("Unstage Hunk"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMutating)
                } else {
                    Button {
                        applyHunk(scope: scope, filePath: filePath, hunk: hunk, reverse: false, cached: true)
                    } label: {
                        Text(OrbitL10n.tr("Stage Hunk"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMutating)

                    Button {
                        pendingDiscardHunk = (path: filePath, hunk: hunk)
                    } label: {
                        Text(OrbitL10n.tr("Discard"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(palette.danger)
                    .disabled(isMutating)
                }
            }

            Button {
                let snippet = OrbitReviewAdapters.hunkTextSnippet(filePath: filePath, hunk: hunk)
                store.openSideQuestionWithContext(
                    title: "/btw · \(OrbitPathLogic.basename(filePath))",
                    contextSnippet: snippet
                )
            } label: {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Ask /btw about this hunk"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.subtleFill.opacity(0.55))
    }

    @ViewBuilder
    private func inlinePatrolFindingRow(
        finding: OrbitPatrolFinding,
        palette: OrbitPalette
    ) -> some View {
        let isExpanded = expandedPatrolFindingIds.contains(finding.id)
        let sevColor: Color = {
            switch finding.severity {
            case .p0: return palette.danger
            case .p1: return palette.warning
            case .p2: return palette.fgSecondary
            }
        }()
        let lineTag = OrbitPatrolReportModel.formatLineRange(startLine: finding.startLine, endLine: finding.endLine)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    if isExpanded {
                        expandedPatrolFindingIds.remove(finding.id)
                    } else {
                        expandedPatrolFindingIds.insert(finding.id)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)

                        Text("\(finding.severity.rawValue) · \(lineTag)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(sevColor)

                        Text(finding.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(isExpanded ? 3 : 1)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 6)

                Button(OrbitL10n.tr("Fix")) {
                    let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(finding: finding)
                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                    store.showToast(OrbitL10n.tr("Sent Patrol fix prompt to Composer"), style: .info)
                }
                .controlSize(.mini)
            }

            if isExpanded {
                if !finding.summary.isEmpty {
                    Text(finding.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                }
                if !finding.suggestedFix.isEmpty {
                    Text("\(OrbitL10n.tr("Fix:")) \(finding.suggestedFix)")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(sevColor.opacity(0.32), lineWidth: 0.5)
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func inlineCommentEditorRow(
        anchor: OrbitInlineCommentAnchor,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                Text(
                    OrbitGitCollabLogic.formatPathLineRange(
                        path: anchor.path,
                        startLine: anchor.startLine,
                        endLine: anchor.endLine,
                        side: anchor.side
                    )
                )
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)

                if anchor.isMultiLine {
                    Text(OrbitL10n.fmt("%d lines", anchor.lineCount))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                } else {
                    Text(OrbitL10n.tr("⇧Click another line for range"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)
                }

                Spacer()
            }

            TextField(OrbitL10n.tr("Add review comment for agent…"), text: $inlineCommentDraftText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .onSubmit { saveInlineComment(anchor: anchor, scopeKey: scopeKey) }

            HStack(spacing: 6) {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    activeCommentAnchor = nil
                    inlineCommentDraftText = ""
                }
                .controlSize(.mini)
                Button(OrbitL10n.tr("Add Comment")) {
                    saveInlineComment(anchor: anchor, scopeKey: scopeKey)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(inlineCommentDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 0.5)
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func inlineSavedCommentRow(
        comment: OrbitReviewCommentDraft,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        let rangeBadge: String? = {
            if let s = comment.startLine, let e = comment.endLine, e > s {
                return "L\(s)-L\(e)"
            }
            return nil
        }()

        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgSecondary)
                .padding(.top, 2)

            if let rangeBadge {
                Text(rangeBadge)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
            }

            Text(comment.comment)
                .font(.system(size: 13))
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()

            Button {
                var list = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
                list.removeAll { $0.id == comment.id }
                store.workbench.reviewCommentsByScopeKey[scopeKey] = list
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgFaint)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Remove Comment"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func inlineCommentsBatchBar(
        comments: [OrbitReviewCommentDraft],
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "text.bubble")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgSecondary)
            Text(OrbitL10n.fmt("%d review comment(s) ready", comments.count))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Spacer()
            Button(OrbitL10n.tr("Clear")) {
                store.workbench.reviewCommentsByScopeKey[scopeKey] = []
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Send to Agent")) {
                let prompt = OrbitGitCollabLogic.formatReviewCommentsPrompt(comments)
                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                store.workbench.reviewCommentsByScopeKey[scopeKey] = []
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.drawer)
    }

    private func saveInlineComment(anchor: OrbitInlineCommentAnchor, scopeKey: String) {
        let trimmed = inlineCommentDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let draft = OrbitReviewCommentDraft(
            id: UUID().uuidString,
            path: anchor.path,
            side: anchor.side,
            lineNumber: anchor.endLine ?? anchor.startLine,
            startLine: anchor.startLine,
            endLine: anchor.endLine,
            code: anchor.codeSnippet,
            comment: trimmed
        )
        var list = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
        list.append(draft)
        store.workbench.reviewCommentsByScopeKey[scopeKey] = list
        activeCommentAnchor = nil
        inlineCommentDraftText = ""
    }

    // MARK: - Scoped Mutation Actions

    private func stagePaths(scope: OrbitInspectorTabScopeContext, paths: [String]) {
        guard let cwd = scope.validCwd else { return }
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await OrbitScopedGitCoordinator.stagePaths(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                paths: paths,
                all: false
            )
        }
    }

    private func unstagePaths(scope: OrbitInspectorTabScopeContext, paths: [String]) {
        guard let cwd = scope.validCwd else { return }
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await OrbitScopedGitCoordinator.unstagePaths(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                paths: paths,
                all: false
            )
        }
    }

    private func stageAll(scope: OrbitInspectorTabScopeContext) {
        guard let cwd = scope.validCwd else { return }
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await OrbitScopedGitCoordinator.stagePaths(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                paths: [],
                all: true
            )
        }
    }

    private func unstageAll(scope: OrbitInspectorTabScopeContext) {
        guard let cwd = scope.validCwd else { return }
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await OrbitScopedGitCoordinator.unstagePaths(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                paths: [],
                all: true
            )
        }
    }

    private func discardFile(scope: OrbitInspectorTabScopeContext, path: String, includeUntracked: Bool) {
        guard let cwd = scope.validCwd else { return }
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await OrbitScopedGitCoordinator.discardFiles(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                paths: [path],
                includeUntracked: includeUntracked
            )
        }
    }

    private func applyHunk(
        scope: OrbitInspectorTabScopeContext,
        filePath: String,
        hunk: OrbitDiffHunk,
        reverse: Bool,
        cached: Bool
    ) {
        guard let cwd = scope.validCwd else { return }
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await OrbitScopedGitCoordinator.applyHunkPatch(
                store: store,
                hostId: scope.hostId,
                cwd: cwd,
                filePath: filePath,
                hunk: hunk,
                reverse: reverse,
                cached: cached
            )
        }
    }

    private func prefixChar(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        case .hunkHeader, .meta: return ""
        }
    }
}
