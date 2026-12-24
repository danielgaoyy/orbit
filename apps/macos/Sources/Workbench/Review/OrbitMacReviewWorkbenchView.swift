import AppKit
import Foundation
import SwiftUI

// MARK: - Full Native Git Review Workbench (*Orbital Quiet Precision*, Scoped Multi-Host Fleet)

struct OrbitMacReviewWorkbenchView: View {
    enum ReviewScope: String, CaseIterable {
        case workingTree
        case sessionTurns
    }

    enum HeaderReviewMode: String, Hashable {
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

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    // Per-scope persisted state (`OrbitReviewScopeViewState`)
    @State var reviewScope: ReviewScope = .workingTree
    @State var showStaged: Bool = false
    @State var wrapLines: Bool = false
    @State var showAllFiles: Bool = false
    @State var selectedFilePath: String?
    @State var fileFilterQuery: String = ""
    @State var collapsedFilePaths: Set<String> = []
    @State var commitDrawerExpanded: Bool = false
    @State var commitMessageDraft: String = ""
    @State var amendCommit: Bool = false
    @State var loadedScopeKey: String? = nil
    @State var lastAppliedInitialPath: String? = nil
    @State var lastFocusNonce: UInt64 = 0

    // Popovers, Panels, Sheets & Inline Confirmations
    @State var showFilePickerPopover: Bool = false
    @State var showBranchPopover: Bool = false
    @State var showStashPopover: Bool = false
    @State var showPatrolPanel: Bool = false
    @State var showCreatePrSheet: Bool = false
    @State var showConflictSheet: Bool = false
    @State var isMutating: Bool = false
    @State var pendingDiscardFile: (path: String, isUntracked: Bool)?
    @State var pendingDiscardHunk: (path: String, hunk: OrbitDiffHunk)?
    @State var pendingRebaseActionConfirm: String?
    @State var scopedPrStatus: FfiPrStatusView? = nil

    // Multi-line inline comments
    @State var activeCommentAnchor: OrbitInlineCommentAnchor?
    @State var inlineCommentDraftText: String = ""

    // Floating Find-in-Diff bar (`⌘F`) + Debounced Off-Main Match Cache (`P2-PERF-05`)
    @State var showFindBar: Bool = false
    @State var findQuery: String = ""
    @State var findCaseSensitive: Bool = false
    @State var activeFindMatchIndex: Int = 0
    @State var findFocusNonce: UInt64 = 0
    @State var cachedFindMatches: [OrbitDiffFindMatch] = []
    @State var cachedFindMatchesByFileLine: [String: [OrbitDiffFindMatch]] = [:]
    @State var lastScheduledFindSignature: String = ""
    @State var findSearchTask: Task<Void, Never>? = nil

    // Expandable hidden context gaps
    @State var expandedGapLinesById: [String: Int] = [:]
    @State var loadingGapIds: Set<String> = []

    // Inline Patrol expanded cards
    @State var expandedPatrolFindingIds: Set<String> = []

    // Keyboard `[` / `]` hunk/file cursor & native AppKit table scroll bridge
    @State var activeJumpTargetIndex: Int? = nil
    @State var nativeDiffScrollTarget: OrbitNativeDiffScrollTarget? = nil
    @State var nativeDiffScrollNonce: UInt64 = 0

    // Bounded LRU diff render cache
    @State var renderCache = OrbitReviewDiffRenderCache()
    @State var renderCacheRevision: UInt64 = 0
    @State var loadingUntrackedPaths: Set<String> = []

    var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var currentHeaderMode: HeaderReviewMode {
        if reviewScope == .sessionTurns { return .turn }
        return showStaged ? .staged : .unstaged
    }

    var currentScopeViewState: OrbitReviewScopeViewState {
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

    var diffCodeFontSize: CGFloat {
        max(11, preferences.density.codeFontSize)
    }

    func resolvedSessionTurnDiffs(for scope: OrbitInspectorTabScopeContext) -> [FfiDiffFile] {
        if let key = scope.sessionScope {
            return store.stagePool.existingStore(for: key)?.sessionTurnDiffs ?? []
        }
        guard scope.matchesActiveStoreHost(store) else { return [] }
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

        // CRITICAL (`P2-PERF-05`): Never read `stage.sessionTurnDiffs` in `body` while `reviewScope == .workingTree`!
        let rawFiles: [FfiDiffFile] = reviewScope == .workingTree
            ? buildWorkingDiffs(review: review, wsKey: wsKey)
            : resolvedSessionTurnDiffs(for: scope)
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
        let prStatus = store.workbench.gitPrStatusByWorkspaceKey[wsKey] ?? scopedPrStatus

        let visibleFilesForFind: [FfiDiffFile] = showAllFiles
            ? filteredFiles
            : (activeDiffFile.map { [$0] } ?? [])
        let findSignature = computeFindSignature(
            visibleFiles: visibleFilesForFind,
            review: review
        )

        GeometryReader { rootGeo in
            let inspectorWidth = max(200, rootGeo.size.width)

            VStack(spacing: 0) {
                paneHeaderRow(
                    palette: palette,
                    scope: scope,
                    wsKey: wsKey,
                    review: review,
                    unstagedCount: unstagedCount,
                    stagedCount: stagedCount,
                    patrolReport: patrolReport,
                    patrolRunning: patrolRunning,
                    activeDiffFile: activeDiffFile,
                    inspectorWidth: inspectorWidth
                )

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
                                    await store.gitContinueOrAbortRebase(
                                        abort: true,
                                        hostId: scope.hostId,
                                        cwd: scope.effectiveCwd
                                    )
                                } else {
                                    let expectedStep = store.workbench.gitRebaseStatusByWorkspaceKey[wsKey]?.currentStep
                                    await store.gitSkipRebaseStep(
                                        expectedStep: expectedStep,
                                        hostId: scope.hostId,
                                        cwd: scope.effectiveCwd
                                    )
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

                if reviewScope == .workingTree,
                   let prStatus,
                   prStatus.availability == .available
                {
                    OrbitMacGitPrStatusBarView(
                        store: store,
                        prStatus: prStatus,
                        scope: scope,
                        palette: palette
                    )
                    OrbitMacHairline()
                }

                if shouldShowConflictBar(wsKey: wsKey) {
                    conflictAndRebaseBanner(
                        scope: scope,
                        wsKey: wsKey,
                        palette: palette,
                        inspectorWidth: inspectorWidth
                    )
                    OrbitMacHairline()
                }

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
                            scope.openFileAtLocation(
                                path: path,
                                line: startLine,
                                endLine: endLine,
                                store: store
                            )
                        },
                        onClose: { showPatrolPanel = false }
                    )
                    OrbitMacHairline()
                }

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
            scheduleFindMatchesIfNeeded(
                signature: findSignature,
                visibleFiles: visibleFilesForFind,
                review: review,
                immediate: true
            )
        }
        .onDisappear {
            findSearchTask?.cancel()
            findSearchTask = nil
            if let loaded = loadedScopeKey {
                store.workbench.storeReviewViewState(currentScopeViewState, forScopeKey: loaded)
            }
        }
        .onChange(of: findSignature) { _, nextSig in
            scheduleFindMatchesIfNeeded(
                signature: nextSig,
                visibleFiles: visibleFilesForFind,
                review: review,
                immediate: false
            )
        }
        .onChange(of: scopeKey) { oldKey, newKey in
            if loadedScopeKey == oldKey {
                store.workbench.storeReviewViewState(currentScopeViewState, forScopeKey: oldKey)
            }
            activeCommentAnchor = nil
            inlineCommentDraftText = ""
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
            activeJumpTargetIndex = nil
        }
        .task(id: "git-review::\(scope.hostId)::\(validCwd)::\(showStaged ? 1 : 0)::\(review == nil && reviewPhase == .idle ? 1 : 0)") {
            guard !scope.hostId.isEmpty, let cwd = scope.validCwd else { return }
            store.requestGitReview(hostId: scope.hostId, cwd: cwd, staged: showStaged)
            if !showStaged && store.gitReview(hostId: scope.hostId, cwd: cwd, staged: true) == nil {
                store.requestGitReview(hostId: scope.hostId, cwd: cwd, staged: true)
            }
            _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(
                store: store,
                hostId: scope.hostId,
                cwd: cwd
            )
        }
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

    // MARK: - Debounced Off-Main Find-in-Diff Cache & Scope Persistence

    private func computeFindSignature(
        visibleFiles: [FfiDiffFile],
        review: FfiGitReview?
    ) -> String {
        guard showFindBar else { return "closed" }
        let trimmed = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "empty" }
        let fileStamp = visibleFiles.map { "\($0.path):\($0.lines.count):\($0.additions):\($0.deletions)" }
            .joined(separator: "|")
        return "\(trimmed)::\(findCaseSensitive ? 1 : 0)::\(preferences.diffLayoutMode.rawValue)::\(review?.diffRevision ?? 0)::\(fileStamp)"
    }

    func scheduleFindMatchesIfNeeded(
        signature: String,
        visibleFiles: [FfiDiffFile],
        review: FfiGitReview?,
        immediate: Bool
    ) {
        guard signature != lastScheduledFindSignature else { return }
        lastScheduledFindSignature = signature
        findSearchTask?.cancel()
        findSearchTask = nil

        let trimmedQuery = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard showFindBar, !trimmedQuery.isEmpty else {
            cachedFindMatches = []
            cachedFindMatchesByFileLine = [:]
            return
        }

        let query = findQuery
        let caseSensitive = findCaseSensitive
        let isSplitMode = preferences.diffLayoutMode == .split

        // Snapshot cache keys + already-computed SBS row maps on MainActor before hopping off-main.
        var cacheKeyByPath: [String: String] = [:]
        var cachedRowMapsByPath: [String: [Int: Int]] = [:]
        if isSplitMode {
            cacheKeyByPath.reserveCapacity(visibleFiles.count)
            for file in visibleFiles {
                let key = fileCacheKey(for: file, review: review)
                cacheKeyByPath[file.path] = key
                if let map = renderCache.cachedSideBySideLineToRowIdMap(forKey: key) {
                    cachedRowMapsByPath[file.path] = map
                }
            }
        }

        findSearchTask = Task { @MainActor in
            if !immediate {
                do {
                    try await Task.sleep(nanoseconds: 85_000_000)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, lastScheduledFindSignature == signature else { return }

            let worker = Task.detached(priority: .userInitiated) {
                var rowMapsByPath = cachedRowMapsByPath
                var builtSbsRowsByKey: [String: [OrbitSideBySideDiffRow]] = [:]

                if isSplitMode {
                    for file in visibleFiles {
                        if Task.isCancelled { return ([OrbitDiffFindMatch](), [String: [OrbitDiffFindMatch]](), [String: [OrbitSideBySideDiffRow]]()) }
                        if rowMapsByPath[file.path] == nil {
                            let rows = OrbitSideBySideDiffBuilder.buildRows(from: file.lines)
                            rowMapsByPath[file.path] = OrbitSideBySideDiffBuilder.sourceLineToRowIdMap(from: rows)
                            if let key = cacheKeyByPath[file.path] {
                                builtSbsRowsByKey[key] = rows
                            }
                        }
                    }
                }

                let matches = OrbitDiffFindLogic.findMatches(
                    in: visibleFiles,
                    query: query,
                    caseSensitive: caseSensitive,
                    rowAnchorResolver: { filePath, lineIdx in
                        if isSplitMode, let rowId = rowMapsByPath[filePath]?[lineIdx] {
                            return OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: filePath, rowId: rowId)
                        }
                        return OrbitDiffFindLogic.unifiedRowAnchorId(filePath: filePath, lineIndex: lineIdx)
                    }
                )
                let indexed = matches.isEmpty ? [:] : OrbitDiffFindLogic.indexByFileAndLine(matches)
                return (matches, indexed, builtSbsRowsByKey)
            }

            let (matches, indexed, builtSbsRowsByKey) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled, lastScheduledFindSignature == signature else { return }
            if !builtSbsRowsByKey.isEmpty {
                for (key, rows) in builtSbsRowsByKey where renderCache.cachedSideBySideRows(forKey: key) == nil {
                    renderCache.storeSideBySideRows(rows, forKey: key)
                }
                renderCacheRevision &+= 1
            }
            cachedFindMatches = matches
            cachedFindMatchesByFileLine = indexed
        }
    }

    func restoreScopeState(for scopeKey: String, preferSavedSelection: Bool) {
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

    func buildWorkingDiffs(review: FfiGitReview?, wsKey: String) -> [FfiDiffFile] {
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

    func filterDiffFiles(_ rawFiles: [FfiDiffFile]) -> [FfiDiffFile] {
        let q = fileFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rawFiles }
        return rawFiles.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }

    static func isUntrackedEntry(_ entry: FfiGitFileEntry) -> Bool {
        entry.untracked || entry.status == "??" || entry.status.lowercased() == "untracked"
    }

    static func isUntrackedPath(_ path: String, in review: FfiGitReview?) -> Bool {
        (review?.changedFiles ?? []).contains { $0.path == path && isUntrackedEntry($0) }
    }
}
