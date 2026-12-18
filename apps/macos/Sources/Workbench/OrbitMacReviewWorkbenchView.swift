import AppKit
import Foundation
import SwiftUI

// MARK: - Side-by-Side Diff Pairing Engine (Pure Logic, Unit Tested by `OrbitMacTests`)

public struct OrbitSideBySideDiffRow: Identifiable, Equatable, Sendable {
    public let id: Int
    public let isHunkHeader: Bool
    public let headerText: String?
    public let leftLine: FfiDiffLine?
    public let rightLine: FfiDiffLine?
    public let sourceLineIndex: Int

    public init(
        id: Int,
        isHunkHeader: Bool = false,
        headerText: String? = nil,
        leftLine: FfiDiffLine? = nil,
        rightLine: FfiDiffLine? = nil,
        sourceLineIndex: Int = -1
    ) {
        self.id = id
        self.isHunkHeader = isHunkHeader
        self.headerText = headerText
        self.leftLine = leftLine
        self.rightLine = rightLine
        self.sourceLineIndex = sourceLineIndex
    }
}

public enum OrbitSideBySideDiffBuilder {
    /// Pairs consecutive `.removed` and `.added` lines into aligned left/right columns while
    /// preserving `.hunkHeader`, `.meta`, and `.context` lines deterministically with exact
    /// source line indices.
    public static func buildRows(from lines: [FfiDiffLine]) -> [OrbitSideBySideDiffRow] {
        var rows: [OrbitSideBySideDiffRow] = []
        rows.reserveCapacity(lines.count)
        var i = 0
        var rowId = 0

        while i < lines.count {
            let line = lines[i]
            switch line.kind {
            case .meta, .hunkHeader:
                rows.append(
                    OrbitSideBySideDiffRow(
                        id: rowId,
                        isHunkHeader: true,
                        headerText: line.content,
                        sourceLineIndex: i
                    )
                )
                rowId += 1
                i += 1

            case .context:
                rows.append(
                    OrbitSideBySideDiffRow(
                        id: rowId,
                        leftLine: line,
                        rightLine: line,
                        sourceLineIndex: i
                    )
                )
                rowId += 1
                i += 1

            case .removed, .added:
                var removedBlock: [(index: Int, line: FfiDiffLine)] = []
                var addedBlock: [(index: Int, line: FfiDiffLine)] = []
                while i < lines.count && lines[i].kind == .removed {
                    removedBlock.append((i, lines[i]))
                    i += 1
                }
                while i < lines.count && lines[i].kind == .added {
                    addedBlock.append((i, lines[i]))
                    i += 1
                }
                let pairCount = max(removedBlock.count, addedBlock.count)
                for p in 0..<pairCount {
                    let leftEntry = p < removedBlock.count ? removedBlock[p] : nil
                    let rightEntry = p < addedBlock.count ? addedBlock[p] : nil
                    rows.append(
                        OrbitSideBySideDiffRow(
                            id: rowId,
                            leftLine: leftEntry?.line,
                            rightLine: rightEntry?.line,
                            sourceLineIndex: leftEntry?.index ?? rightEntry?.index ?? -1
                        )
                    )
                    rowId += 1
                }
            }
        }
        return rows
    }
}

@MainActor
private final class OrbitReviewDiffRenderCache {
    private static let maxEntries = 48

    private var hunksByKey: [String: [Int: OrbitDiffHunk]] = [:]
    private var hunkOrder: [String] = []
    private var sideBySideByKey: [String: [OrbitSideBySideDiffRow]] = [:]
    private var sideBySideOrder: [String] = []

    func cachedHunks(forKey key: String) -> [Int: OrbitDiffHunk]? {
        hunksByKey[key]
    }

    func storeHunks(_ hunks: [OrbitDiffHunk], forKey key: String) {
        var map: [Int: OrbitDiffHunk] = [:]
        map.reserveCapacity(hunks.count)
        for hunk in hunks {
            map[hunk.headerLineIndex] = hunk
        }
        hunksByKey[key] = map
        touch(key, order: &hunkOrder, storage: &hunksByKey)
    }

    func cachedSideBySideRows(forKey key: String) -> [OrbitSideBySideDiffRow]? {
        sideBySideByKey[key]
    }

    func storeSideBySideRows(_ rows: [OrbitSideBySideDiffRow], forKey key: String) {
        sideBySideByKey[key] = rows
        touch(key, order: &sideBySideOrder, storage: &sideBySideByKey)
    }

    private func touch<T>(_ key: String, order: inout [String], storage: inout [String: T]) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
        while order.count > Self.maxEntries {
            let evicted = order.removeFirst()
            storage.removeValue(forKey: evicted)
        }
    }
}

// MARK: - Pure Review Adapters (FFI <-> OrbitWorkbenchParityLogic)

private enum OrbitReviewAdapters {
    static func toGitDiffLines(_ lines: [FfiDiffLine]) -> [OrbitGitDiffLine] {
        lines.map { line in
            let kind: OrbitGitDiffLineKind
            switch line.kind {
            case .context: kind = .context
            case .added: kind = .added
            case .removed: kind = .removed
            case .hunkHeader: kind = .hunkHeader
            case .meta: kind = .meta
            }
            return OrbitGitDiffLine(
                kind: kind,
                oldLine: line.oldLine.map(Int.init),
                newLine: line.newLine.map(Int.init),
                content: line.content
            )
        }
    }

    static func hunkTextSnippet(filePath: String, hunk: OrbitDiffHunk) -> String {
        var out: [String] = ["\(filePath) \(hunk.header ?? "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@")"]
        for line in hunk.lines.prefix(40) {
            let prefix: String
            switch line.kind {
            case .added: prefix = "+"
            case .removed: prefix = "-"
            case .context: prefix = " "
            case .hunkHeader, .meta: prefix = ""
            }
            out.append(prefix + line.content)
        }
        return out.joined(separator: "\n")
    }

    static func toPrStatusSummary(_ pr: GitPrStatus) -> OrbitPrStatusSummary {
        let checks = pr.checks.map { item -> OrbitPrCheckItem in
            let state: OrbitPrCheckState
            switch item.state {
            case .passing: state = .passing
            case .failing: state = .failing
            case .pending: state = .pending
            case .neutral: state = .skipped
            }
            return OrbitPrCheckItem(
                name: item.name,
                state: state,
                workflow: item.workflow,
                rawConclusion: item.rawConclusion,
                detailsUrl: item.detailsUrl
            )
        }
        let comments = pr.reviewComments.map { c -> OrbitPrReviewCommentItem in
            let kind: OrbitPrReviewCommentKind
            switch c.kind.lowercased() {
            case "review_summary": kind = .reviewSummary
            case "issue_comment": kind = .issueComment
            default: kind = .reviewThread
            }
            return OrbitPrReviewCommentItem(
                author: c.author,
                kind: kind,
                body: c.body,
                path: c.path,
                startLine: c.startLine.map(Int.init),
                line: c.line.map(Int.init),
                isResolved: c.isResolved,
                isOutdated: c.isOutdated
            )
        }
        return OrbitPrStatusSummary(
            number: pr.number.map(Int.init),
            title: pr.title,
            url: pr.url,
            headRef: pr.headRef,
            baseRef: pr.baseRef,
            checks: checks,
            reviewComments: comments
        )
    }
}

private struct OrbitInlineCommentAnchor: Equatable {
    let path: String
    let lineIndex: Int
    let side: OrbitDiffSide
    let lineNumber: Int?
    let code: String
}

// MARK: - Full Native Git Review Workbench

struct OrbitMacReviewWorkbenchView: View {
    enum ReviewScope: String, CaseIterable {
        case workingTree
        case sessionTurns
    }

    enum DiffLayoutMode: String, CaseIterable {
        case unified
        case sideBySide
    }

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let initialSelectedPath: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var reviewScope: ReviewScope = .workingTree
    @State private var layoutMode: DiffLayoutMode = .unified
    @State private var showStaged: Bool = false
    @State private var wrapLines: Bool = false
    @State private var showAllFiles: Bool = false
    @State private var selectedFilePath: String?
    @State private var fileFilterQuery: String = ""
    @State private var collapsedFilePaths: Set<String> = []
    @State private var showStashPopover: Bool = false
    @State private var showPatrolPanel: Bool = false
    @State private var showCreatePrSheet: Bool = false
    @State private var showConflictSheet: Bool = false
    @State private var isMutating: Bool = false

    @State private var pendingDiscardFile: (path: String, isUntracked: Bool)?
    @State private var pendingDiscardHunk: (path: String, hunk: OrbitDiffHunk)?
    @State private var pendingRebaseActionConfirm: String?

    @State private var activeCommentAnchor: OrbitInlineCommentAnchor?
    @State private var inlineCommentDraftText: String = ""

    @State private var renderCache = OrbitReviewDiffRenderCache()
    @State private var renderCacheRevision: UInt64 = 0
    @State private var loadingUntrackedPaths: Set<String> = []

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let wsKey = store.workspaceStorageKey()
        let scopeKey = store.activeScope?.storageKey ?? wsKey
        let review = store.activeGitReview
        let sessionDiffs = store.activeStageStore?.sessionTurnDiffs ?? []
        let workingDiffs: [FfiDiffFile] = {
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
        }()
        let rawFiles = reviewScope == .workingTree ? workingDiffs : sessionDiffs
        let filteredFiles: [FfiDiffFile] = {
            let q = fileFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return rawFiles }
            return rawFiles.filter { $0.path.localizedCaseInsensitiveContains(q) }
        }()
        let activePath = selectedFilePath ?? initialSelectedPath ?? filteredFiles.first?.path
        let activeDiffFile = filteredFiles.first(where: { $0.path == activePath }) ?? filteredFiles.first
        let viewedPaths = store.workbench.viewedDiffPathsByScopeKey[scopeKey] ?? []
        let reviewComments = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
        let patrolReport = store.ui.patrolReportByWorkspaceKey[wsKey]
        let patrolRunning = store.workbench.isPatrolRunningByWorkspaceKey[wsKey] ?? false
        let unstagedCount = store.workbench.gitUnstagedCountByWorkspaceKey[wsKey]
            ?? (review?.changedFiles.filter { !$0.staged || $0.untracked }.count ?? 0)
        let stagedCount = store.workbench.gitStagedCountByWorkspaceKey[wsKey]
            ?? (review?.changedFiles.filter(\.staged).count ?? 0)

        VStack(spacing: 0) {
            // Row 1: Branch, Ahead/Behind, Worktree Handoff, Stash Popover, Create PR, Patrol, /btw, Refresh
            topPrimaryToolbar(
                palette: palette,
                review: review,
                patrolReport: patrolReport,
                patrolRunning: patrolRunning,
                activeDiffFile: activeDiffFile
            )

            OrbitMacHairline()

            // Row 2: Working Tree | Session Turns + Unstaged/Staged + Layout/Wrap/Collapse
            secondaryControlsToolbar(
                palette: palette,
                workingCount: workingDiffs.count,
                sessionCount: sessionDiffs.count,
                unstagedCount: unstagedCount,
                stagedCount: stagedCount,
                filteredFiles: filteredFiles
            )

            OrbitMacHairline()

            // PR Status Bar (zero-chrome when no PR exists; live 30s CI polling when visible)
            if reviewScope == .workingTree,
               let prStatus = store.workbench.activeGitPrStatus,
               prStatus.availability == .available {
                OrbitMacGitPrStatusBarView(
                    store: store,
                    prStatus: prStatus,
                    palette: palette
                )
                OrbitMacHairline()
            }

            // Rebase / Merge / Cherry-pick Control Bar & Conflict Trigger
            if shouldShowConflictBar {
                conflictAndRebaseBanner(palette: palette)
                OrbitMacHairline()
            }

            // Orbit Patrol Report Panel (when toggled or report available & opened)
            if showPatrolPanel {
                OrbitMacPatrolReportPanelView(
                    store: store,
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
            if reviewScope == .sessionTurns || (review?.isGitRepo == true) {
                if filteredFiles.isEmpty && rawFiles.isEmpty {
                    emptyDiffState(palette: palette)
                } else {
                    fileStripAndFilterBar(
                        palette: palette,
                        rawFiles: rawFiles,
                        filteredFiles: filteredFiles,
                        activeDiffFile: activeDiffFile,
                        viewedPaths: viewedPaths,
                        changedFiles: review?.changedFiles ?? []
                    )

                    OrbitMacHairline()

                    if showAllFiles {
                        stackedAllFilesDiffView(
                            files: filteredFiles,
                            review: review,
                            scopeKey: scopeKey,
                            viewedPaths: viewedPaths,
                            reviewComments: reviewComments,
                            palette: palette
                        )
                    } else if let file = activeDiffFile {
                        singleFileDiffView(
                            file: file,
                            review: review,
                            scopeKey: scopeKey,
                            viewedPaths: viewedPaths,
                            reviewComments: reviewComments,
                            palette: palette
                        )
                    } else {
                        Text(OrbitL10n.tr("No files match the current filter."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    // Batch Inline Review Comments Dock
                    if !reviewComments.isEmpty {
                        OrbitMacHairline()
                        inlineCommentsBatchBar(
                            comments: reviewComments,
                            scopeKey: scopeKey,
                            palette: palette
                        )
                    }
                }

                // Collapsible Commit Drawer (Working Tree mode: stays mounted outside empty-diff check
                // whenever staged, unstaged, or unpushed commits exist so staging all files on the
                // Unstaged tab never hides Commit / Push!)
                if reviewScope == .workingTree,
                   (stagedCount > 0 || unstagedCount > 0 || (review?.ahead ?? 0) > 0) {
                    OrbitMacHairline()
                    OrbitMacReviewCommitFooter(
                        store: store,
                        palette: palette,
                        wsKey: wsKey,
                        isMutating: $isMutating,
                        showStaged: showStaged,
                        aheadCount: Int(review?.ahead ?? 0),
                        onStageAll: stageAll,
                        onUnstageAll: unstageAll
                    )
                }
            } else {
                Text(OrbitL10n.tr("Not a Git repository"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeCwd)::\(showStaged)::\(initialSelectedPath ?? "")") {
            if let initialSelectedPath, !initialSelectedPath.isEmpty {
                selectedFilePath = initialSelectedPath
                showAllFiles = false
            }
            await store.refreshGitReview(staged: showStaged)
            await store.refreshGitStashesAndConflicts()
        }
        // Synthesize diff preview on demand when an untracked file is selected in Unstaged mode.
        .task(id: "untracked-diff::\(wsKey)::\(activeDiffFile?.path ?? "")::\(activeDiffFile?.lines.count ?? 0)::\(showStaged)::\(reviewScope.rawValue)") {
            guard reviewScope == .workingTree,
                  !showStaged,
                  let file = activeDiffFile,
                  file.lines.isEmpty,
                  Self.isUntrackedPath(file.path, in: review) else { return }
            let targetPath = file.path
            loadingUntrackedPaths.insert(targetPath)
            defer { loadingUntrackedPaths.remove(targetPath) }
            _ = await store.fetchUntrackedFileDiff(path: targetPath)
        }
        // Live 30-second PR CI status polling while the Review tab is visible.
        .task(id: "pr-poll::\(store.fleet.selectedHostId ?? "")::\(store.activeCwd)") {
            while !Task.isCancelled {
                _ = await store.fetchGitPrStatus()
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
            }
        }
        .sheet(isPresented: $showCreatePrSheet) {
            OrbitMacCreatePrSheet(
                store: store,
                preferences: preferences,
                currentBranch: review?.branch
            )
        }
        .sheet(isPresented: $showConflictSheet) {
            OrbitMacGitConflictResolverSheet(
                store: store,
                preferences: preferences
            )
        }
        .confirmationDialog(
            OrbitL10n.tr("Discard local changes?"),
            isPresented: Binding(
                get: { pendingDiscardFile != nil },
                set: { if !$0 { pendingDiscardFile = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Discard Changes"), role: .destructive) {
                if let target = pendingDiscardFile {
                    pendingDiscardFile = nil
                    discardFile(path: target.path, includeUntracked: target.isUntracked)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDiscardFile = nil
            }
        } message: {
            if let target = pendingDiscardFile {
                let suffix = target.isUntracked ? " (\(OrbitL10n.tr("untracked file will be deleted")))" : ""
                Text(OrbitPathLogic.shortPath(target.path) + suffix)
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Discard this diff hunk?"),
            isPresented: Binding(
                get: { pendingDiscardHunk != nil },
                set: { if !$0 { pendingDiscardHunk = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Discard Hunk"), role: .destructive) {
                if let target = pendingDiscardHunk {
                    pendingDiscardHunk = nil
                    applyHunk(filePath: target.path, hunk: target.hunk, reverse: true, cached: false)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDiscardHunk = nil
            }
        } message: {
            Text(pendingDiscardHunk.map { OrbitPathLogic.shortPath($0.path) } ?? "")
        }
        .confirmationDialog(
            pendingRebaseActionConfirm == "abort"
                ? OrbitL10n.tr("Abort active rebase?")
                : OrbitL10n.tr("Skip current rebase commit?"),
            isPresented: Binding(
                get: { pendingRebaseActionConfirm != nil },
                set: { if !$0 { pendingRebaseActionConfirm = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(
                pendingRebaseActionConfirm == "abort" ? OrbitL10n.tr("Abort Rebase") : OrbitL10n.tr("Skip Commit"),
                role: .destructive
            ) {
                let action = pendingRebaseActionConfirm
                pendingRebaseActionConfirm = nil
                Task { @MainActor in
                    if action == "abort" {
                        await store.gitContinueOrAbortRebase(abort: true)
                    } else {
                        await store.gitSkipRebaseStep(expectedStep: store.workbench.activeGitRebaseStatus?.currentStep)
                    }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingRebaseActionConfirm = nil
            }
        }
    }

    // MARK: - Top Toolbars

    @ViewBuilder
    private func topPrimaryToolbar(
        palette: OrbitPalette,
        review: FfiGitReview?,
        patrolReport: OrbitPatrolReport?,
        patrolRunning: Bool,
        activeDiffFile: FfiDiffFile?
    ) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(review?.branch ?? OrbitL10n.tr("Git Review"))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if let review, review.ahead > 0 || review.behind > 0 {
                    HStack(spacing: 3) {
                        if review.ahead > 0 {
                            Text("↑\(review.ahead)")
                                .foregroundStyle(palette.direct)
                        }
                        if review.behind > 0 {
                            Text("↓\(review.behind)")
                                .foregroundStyle(palette.warning)
                        }
                    }
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.subtleFill, in: Capsule())
                }
            }

            Spacer(minLength: 4)

            if let scope = store.activeScope, review?.isGitRepo == true {
                let isWorktree = store.activeAgent?.worktreeBranch?.isEmpty == false
                Button {
                    store.openWorktreeHandoffSheet(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        direction: isWorktree ? .worktreeToLocal : .localToWorktree
                    )
                } label: {
                    Image(systemName: isWorktree ? "arrow.down.left.circle" : "arrow.up.right.circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 24, height: 24)
                        .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(isWorktree ? OrbitL10n.tr("Worktree Handoff: Apply to Local") : OrbitL10n.tr("Move to Isolated Worktree"))
            }

            // Stash & Rebase Popover Button
            Button {
                showStashPopover.toggle()
                if showStashPopover {
                    Task { @MainActor in
                        await store.fetchGitStashes()
                        _ = await store.fetchGitBranches()
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "tray.full")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(OrbitL10n.tr("Stash"))
                        .font(.system(size: 11, weight: .medium))
                    if !store.activeGitStashes.isEmpty {
                        Text("\(store.activeGitStashes.count)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(palette.accentSky.opacity(0.18), in: Capsule())
                            .foregroundStyle(palette.accentSky)
                    }
                }
                .foregroundStyle(palette.fgSecondary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(showStashPopover ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showStashPopover, arrowEdge: .bottom) {
                OrbitMacGitStashAndRebasePopover(store: store, preferences: preferences) {
                    showStashPopover = false
                }
            }

            // Create PR Button
            if review?.isGitRepo == true {
                Button {
                    showCreatePrSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.pull")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(OrbitL10n.tr("PR"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(palette.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Create Pull Request…"))
            }

            // Orbit Patrol Report Button
            Button {
                if patrolReport == nil && !patrolRunning {
                    showPatrolPanel = true
                    Task { @MainActor in
                        _ = await store.runPrPatrolAndStoreReport()
                    }
                } else {
                    showPatrolPanel.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    if patrolRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    Text(OrbitL10n.tr("Patrol"))
                        .font(.system(size: 11, weight: .medium))
                    if let count = patrolReport?.findings.count, count > 0 {
                        Text("\(count)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(palette.warning.opacity(0.2), in: Capsule())
                            .foregroundStyle(palette.warning)
                    }
                }
                .foregroundStyle(showPatrolPanel ? palette.accentSky : palette.fgSecondary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(showPatrolPanel ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Orbit Patrol AI Code Review"))

            // Ask /btw about current diff
            if let file = activeDiffFile {
                Button {
                    let snippet = file.lines.prefix(60).map { prefixChar(for: $0.kind) + $0.content }.joined(separator: "\n")
                    store.openSideQuestionWithContext(
                        title: "/btw",
                        contextSnippet: "Diff for \(file.path):\n\(snippet)"
                    )
                } label: {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Ask /btw about this diff"))
            }

            Button {
                Task { @MainActor in
                    await store.refreshGitReview(staged: showStaged)
                    await store.refreshGitStashesAndConflicts()
                    _ = await store.fetchGitPrStatus()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Refresh Git Review"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func secondaryControlsToolbar(
        palette: OrbitPalette,
        workingCount: Int,
        sessionCount: Int,
        unstagedCount: Int,
        stagedCount: Int,
        filteredFiles: [FfiDiffFile]
    ) -> some View {
        HStack(spacing: 8) {
            // Working Tree | Session Turns Scope Switcher (`GIT-01`)
            Picker("", selection: $reviewScope) {
                Text("\(OrbitL10n.tr("Working Tree")) (\(workingCount))").tag(ReviewScope.workingTree)
                Text("\(OrbitL10n.tr("Session Turns")) (\(sessionCount))").tag(ReviewScope.sessionTurns)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(maxWidth: 230)

            if reviewScope == .workingTree {
                Picker("", selection: $showStaged) {
                    Text("\(OrbitL10n.tr("Unstaged")) (\(unstagedCount))").tag(false)
                    Text("\(OrbitL10n.tr("Staged")) (\(stagedCount))").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 175)
            }

            Spacer(minLength: 4)

            if showAllFiles && filteredFiles.count > 1 {
                let allCollapsed = filteredFiles.allSatisfy { collapsedFilePaths.contains($0.path) }
                Button {
                    if allCollapsed {
                        collapsedFilePaths.removeAll()
                    } else {
                        collapsedFilePaths = Set(filteredFiles.map(\.path))
                    }
                } label: {
                    Image(systemName: allCollapsed ? "arrow.up.and.down.text.horizontal" : "rectangle.compress.vertical")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(allCollapsed ? OrbitL10n.tr("Expand All Files") : OrbitL10n.tr("Collapse All Files"))
            }

            Button {
                wrapLines.toggle()
            } label: {
                Image(systemName: "text.word.spacing")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(wrapLines ? palette.accentSky : palette.fgMuted)
                    .frame(width: 22, height: 22)
                    .background(wrapLines ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Toggle Line Wrap"))

            Picker("", selection: $layoutMode) {
                Image(systemName: "rectangle.grid.1x2").tag(DiffLayoutMode.unified)
                Image(systemName: "rectangle.split.2x1").tag(DiffLayoutMode.sideBySide)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 60)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.drawer)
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
    private func conflictAndRebaseBanner(palette: OrbitPalette) -> some View {
        let rebase = store.workbench.activeGitRebaseStatus
        let conflictCount = max(store.activeGitConflicts.count, rebase?.conflictedFiles.count ?? 0)

        HStack(spacing: 8) {
            Image(systemName: conflictCount > 0 ? "exclamationmark.triangle.fill" : "arrow.triangle.merge")
                .font(.system(size: 12))
                .foregroundStyle(conflictCount > 0 ? palette.danger : palette.warning)

            VStack(alignment: .leading, spacing: 1) {
                let headline: String = {
                    if let rebase, rebase.inProgress {
                        let stepText = (rebase.currentStep != nil && rebase.totalSteps != nil)
                            ? " (\(rebase.currentStep ?? 0)/\(rebase.totalSteps ?? 0))"
                            : ""
                        let branchText = rebase.headName.map { " \($0)" } ?? ""
                        let ontoText = rebase.onto.map { " → \($0.prefix(12))" } ?? ""
                        return "\(OrbitL10n.tr("Rebase in progress"))\(branchText)\(ontoText)\(stepText)"
                    }
                    if rebase?.mergeInProgress == true {
                        return OrbitL10n.tr("Merge in progress")
                    }
                    if rebase?.cherryPickInProgress == true {
                        return OrbitL10n.tr("Cherry-pick in progress")
                    }
                    return "\(conflictCount) \(OrbitL10n.tr("conflict file(s) detected"))"
                }()
                Text(headline)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if let msg = rebase?.stoppedMessage, !msg.isEmpty {
                    Text(msg)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if conflictCount > 0 {
                Button(OrbitL10n.tr("Resolve…")) {
                    showConflictSheet = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }

            if rebase?.inProgress == true {
                Button(OrbitL10n.tr("Continue")) {
                    Task { @MainActor in await store.gitContinueOrAbortRebase(abort: false) }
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
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background((conflictCount > 0 ? palette.danger : palette.warning).opacity(0.13))
    }

    // MARK: - File Strip (`All (N)` + Pills + Search Filter)

    @ViewBuilder
    private func fileStripAndFilterBar(
        palette: OrbitPalette,
        rawFiles: [FfiDiffFile],
        filteredFiles: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        viewedPaths: Set<String>,
        changedFiles: [FfiGitFileEntry]
    ) -> some View {
        let untrackedSet = Set(changedFiles.filter { Self.isUntrackedEntry($0) }.map(\.path))

        VStack(spacing: 0) {
            if rawFiles.count > 3 || !fileFilterQuery.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgMuted)
                    TextField(OrbitL10n.tr("Filter changed files…"), text: $fileFilterQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                    if !fileFilterQuery.isEmpty {
                        Button {
                            fileFilterQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.drawer)
                OrbitMacHairline()
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    Button {
                        showAllFiles = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 10))
                            Text("\(OrbitL10n.tr("All")) (\(filteredFiles.count))")
                                .font(.system(size: 11, weight: showAllFiles ? .semibold : .medium))
                        }
                        .foregroundStyle(showAllFiles ? palette.fgPrimary : palette.fgSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            showAllFiles ? palette.activeRowFill : palette.elevated,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)

                    ForEach(filteredFiles, id: \.path) { file in
                        let isSelected = !showAllFiles && file.path == activeDiffFile?.path
                        let isViewed = viewedPaths.contains(file.path)
                        let isUntracked = untrackedSet.contains(file.path)
                        Button {
                            showAllFiles = false
                            selectedFilePath = file.path
                            if isUntracked && file.lines.isEmpty {
                                let pathToFetch = file.path
                                Task { @MainActor in
                                    _ = await store.fetchUntrackedFileDiff(path: pathToFetch)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isViewed {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(palette.direct)
                                } else {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                        .font(.system(size: 10))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                Text(OrbitPathLogic.basename(file.path))
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                                if isUntracked {
                                    Text("U")
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundStyle(palette.warning)
                                }
                                Text("+\(file.additions)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.added)
                                Text("-\(file.deletions)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.removed)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                isSelected ? palette.activeRowFill : palette.elevated,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(palette.drawer)
        }
    }

    // MARK: - Single File & Stacked All-Files Diff Views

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

    @ViewBuilder
    private func singleFileDiffView(
        file: FfiDiffFile,
        review: FfiGitReview?,
        scopeKey: String,
        viewedPaths: Set<String>,
        reviewComments: [OrbitReviewCommentDraft],
        palette: OrbitPalette
    ) -> some View {
        fileActionHeader(
            file: file,
            review: review,
            scopeKey: scopeKey,
            isViewed: viewedPaths.contains(file.path),
            isCollapsible: false,
            isCollapsed: false,
            palette: palette
        )

        OrbitMacHairline()

        ScrollView(wrapLines ? [.vertical] : [.vertical, .horizontal]) {
            let cacheKey = fileCacheKey(for: file, review: review)
            if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
                HStack(spacing: 8) {
                    if loadingUntrackedPaths.contains(file.path) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Loading untracked file preview…"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                    } else {
                        Text(OrbitL10n.tr("Untracked file has no text diff preview (empty or binary)."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                        Button(OrbitL10n.tr("Reload Diff")) {
                            let targetPath = file.path
                            loadingUntrackedPaths.insert(targetPath)
                            Task { @MainActor in
                                defer { loadingUntrackedPaths.remove(targetPath) }
                                _ = await store.fetchUntrackedFileDiff(path: targetPath)
                            }
                        }
                        .controlSize(.mini)
                    }
                }
                .padding(16)
            } else if layoutMode == .unified {
                unifiedDiffBody(
                    file: file,
                    cacheKey: cacheKey,
                    identityKey: cacheKey,
                    scopeKey: scopeKey,
                    reviewComments: reviewComments,
                    palette: palette
                )
            } else {
                sideBySideDiffBody(
                    file: file,
                    cacheKey: cacheKey,
                    identityKey: "sbs::\(cacheKey)",
                    scopeKey: scopeKey,
                    palette: palette
                )
            }
        }
        .background(palette.code)
    }

    @ViewBuilder
    private func stackedAllFilesDiffView(
        files: [FfiDiffFile],
        review: FfiGitReview?,
        scopeKey: String,
        viewedPaths: Set<String>,
        reviewComments: [OrbitReviewCommentDraft],
        palette: OrbitPalette
    ) -> some View {
        ScrollView(wrapLines ? [.vertical] : [.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(files, id: \.path) { file in
                    let isCollapsed = collapsedFilePaths.contains(file.path)
                    fileActionHeader(
                        file: file,
                        review: review,
                        scopeKey: scopeKey,
                        isViewed: viewedPaths.contains(file.path),
                        isCollapsible: true,
                        isCollapsed: isCollapsed,
                        palette: palette
                    )
                    OrbitMacHairline()
                    if !isCollapsed {
                        let cacheKey = fileCacheKey(for: file, review: review)
                        if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
                            HStack(spacing: 8) {
                                Text(OrbitL10n.tr("Untracked file"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Button(OrbitL10n.tr("Load Diff")) {
                                    let pathToFetch = file.path
                                    Task { @MainActor in
                                        _ = await store.fetchUntrackedFileDiff(path: pathToFetch)
                                    }
                                }
                                .controlSize(.mini)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        } else if layoutMode == .unified {
                            unifiedDiffBody(
                                file: file,
                                cacheKey: cacheKey,
                                identityKey: "all::\(cacheKey)",
                                scopeKey: scopeKey,
                                reviewComments: reviewComments,
                                palette: palette
                            )
                        } else {
                            sideBySideDiffBody(
                                file: file,
                                cacheKey: cacheKey,
                                identityKey: "all-sbs::\(cacheKey)",
                                scopeKey: scopeKey,
                                palette: palette
                            )
                        }
                        OrbitMacHairline()
                    }
                }
            }
        }
        .background(palette.code)
    }

    @ViewBuilder
    private func fileActionHeader(
        file: FfiDiffFile,
        review: FfiGitReview?,
        scopeKey: String,
        isViewed: Bool,
        isCollapsible: Bool,
        isCollapsed: Bool,
        palette: OrbitPalette
    ) -> some View {
        let isUntracked = Self.isUntrackedPath(file.path, in: review)

        HStack(spacing: 6) {
            if isCollapsible {
                Button {
                    if isCollapsed {
                        collapsedFilePaths.remove(file.path)
                    } else {
                        collapsedFilePaths.insert(file.path)
                    }
                } label: {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
            }

            Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                .font(.system(size: 10.5))
                .foregroundStyle(palette.fgMuted)

            Text(OrbitPathLogic.shortPath(file.path))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            if isUntracked {
                Text(OrbitL10n.tr("Untracked"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.warning.opacity(0.15), in: Capsule())
            }

            Spacer(minLength: 4)

            // Viewed Checkmark (`GIT-03`)
            Button {
                var set = store.workbench.viewedDiffPathsByScopeKey[scopeKey] ?? []
                if isViewed {
                    set.remove(file.path)
                } else {
                    set.insert(file.path)
                    if isCollapsible {
                        collapsedFilePaths.insert(file.path)
                    }
                }
                store.workbench.viewedDiffPathsByScopeKey[scopeKey] = set
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: isViewed ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 10.5))
                    Text(OrbitL10n.tr("Viewed"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(isViewed ? palette.direct : palette.fgMuted)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(isViewed ? palette.direct.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)

            OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                store.openFileAtLocation(path: file.path)
            }

            if reviewScope == .workingTree {
                if showStaged {
                    OrbitMacPillButton(title: OrbitL10n.tr("Unstage"), systemImage: "minus.circle") {
                        unstagePaths([file.path])
                    }
                    .disabled(isMutating)
                } else {
                    OrbitMacPillButton(title: OrbitL10n.tr("Stage"), systemImage: "plus.circle") {
                        stagePaths([file.path])
                    }
                    .disabled(isMutating)

                    OrbitMacPillButton(title: OrbitL10n.tr("Discard"), systemImage: "arrow.uturn.backward", tint: palette.danger) {
                        pendingDiscardFile = (path: file.path, isUntracked: isUntracked)
                    }
                    .disabled(isMutating)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.elevated.opacity(0.75))
    }

    // MARK: - Unified Diff Renderer (with Cached Hunk Parsing + Inline Comments + Quote + /btw)

    private func ensureHunksCached(for lines: [FfiDiffLine], cacheKey: String) async {
        guard renderCache.cachedHunks(forKey: cacheKey) == nil else { return }
        if lines.count <= 1_000 {
            let parsed = OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
            renderCache.storeHunks(parsed, forKey: cacheKey)
            renderCacheRevision &+= 1
        } else {
            let worker = Task.detached(priority: .userInitiated) {
                OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
            }
            let parsed = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            renderCache.storeHunks(parsed, forKey: cacheKey)
            renderCacheRevision &+= 1
        }
    }

    @ViewBuilder
    private func unifiedDiffBody(
        file: FfiDiffFile,
        cacheKey: String,
        identityKey: String,
        scopeKey: String,
        reviewComments: [OrbitReviewCommentDraft],
        palette: OrbitPalette
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: cacheKey) ?? [:]

        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(file.lines.indices, id: \.self) { idx in
                if file.lines.indices.contains(idx) {
                    let line = file.lines[idx]
                    if line.kind == .hunkHeader {
                        if let hunk = hunksByHeaderIndex[idx] {
                            hunkHeaderRow(
                                filePath: file.path,
                                hunk: hunk,
                                headerText: line.content,
                                palette: palette
                            )
                        } else {
                            Text(line.content)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.accentSky)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.accentSky.opacity(0.08))
                        }
                    } else {
                        let lineSide: OrbitDiffSide = line.kind == .removed ? .old : .new
                        let lineNum: Int? = (lineSide == .old ? line.oldLine : line.newLine).map(Int.init)
                        let matchingComments = reviewComments.filter {
                            $0.path == file.path && $0.side == lineSide && $0.lineNumber == lineNum && lineNum != nil
                        }
                        let isCommentEditorOpen = activeCommentAnchor?.path == file.path && activeCommentAnchor?.lineIndex == idx

                        OrbitUnifiedDiffLineRow(
                            line: line,
                            prefix: prefixChar(for: line.kind),
                            codeFontSize: preferences.density.codeFontSize - 1,
                            wrapLines: wrapLines,
                            foreground: lineForeground(for: line.kind, palette: palette),
                            background: lineBackground(for: line.kind, palette: palette),
                            palette: palette,
                            onComment: {
                                activeCommentAnchor = OrbitInlineCommentAnchor(
                                    path: file.path,
                                    lineIndex: idx,
                                    side: lineSide,
                                    lineNumber: lineNum,
                                    code: line.content
                                )
                                inlineCommentDraftText = ""
                            },
                            onQuote: {
                                let rangeStr = lineNum.map { "L\($0)" } ?? ""
                                store.attachDiffQuoteToComposer(
                                    path: file.path,
                                    lineRange: rangeStr,
                                    snippet: prefixChar(for: line.kind) + line.content
                                )
                            },
                            onAskBtw: {
                                let loc = lineNum.map { "\(file.path):L\($0)" } ?? file.path
                                store.openSideQuestionWithContext(
                                    title: "/btw",
                                    contextSnippet: "\(loc)\n\(prefixChar(for: line.kind))\(line.content)"
                                )
                            }
                        )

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
        .task(id: "hunks::\(cacheKey)") {
            await ensureHunksCached(for: file.lines, cacheKey: cacheKey)
        }
    }

    @ViewBuilder
    private func hunkHeaderRow(
        filePath: String,
        hunk: OrbitDiffHunk,
        headerText: String,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 6) {
            Text(headerText)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.accentSky)
                .lineLimit(1)

            Spacer(minLength: 8)

            if reviewScope == .workingTree && !hunk.truncated {
                if showStaged {
                    Button {
                        applyHunk(filePath: filePath, hunk: hunk, reverse: true, cached: true)
                    } label: {
                        Label(OrbitL10n.tr("Unstage Hunk"), systemImage: "minus.circle")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMutating)
                } else {
                    Button {
                        applyHunk(filePath: filePath, hunk: hunk, reverse: false, cached: true)
                    } label: {
                        Label(OrbitL10n.tr("Stage Hunk"), systemImage: "plus.circle")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMutating)

                    Button {
                        pendingDiscardHunk = (path: filePath, hunk: hunk)
                    } label: {
                        Label(OrbitL10n.tr("Discard"), systemImage: "arrow.uturn.backward")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(palette.danger)
                    .disabled(isMutating)
                }
            }

            Button {
                let snippet = OrbitReviewAdapters.hunkTextSnippet(filePath: filePath, hunk: hunk)
                store.openSideQuestionWithContext(title: "/btw", contextSnippet: snippet)
            } label: {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Ask /btw about this hunk"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accentSky.opacity(0.09))
    }

    // MARK: - Inline Diff Comments UI

    @ViewBuilder
    private func inlineCommentEditorRow(
        anchor: OrbitInlineCommentAnchor,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitGitCollabLogic.formatPathLineRange(path: anchor.path, startLine: anchor.lineNumber, endLine: anchor.lineNumber, side: anchor.side))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
            }
            TextField(OrbitL10n.tr("Add review comment for agent…"), text: $inlineCommentDraftText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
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
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.accentSky.opacity(0.45), lineWidth: 0.75)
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
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 10))
                .foregroundStyle(palette.accentSky)
                .padding(.top, 2)
            Text(comment.comment)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgPrimary)
            Spacer()
            Button {
                var list = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
                list.removeAll { $0.id == comment.id }
                store.workbench.reviewCommentsByScopeKey[scopeKey] = list
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.fgFaint)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.accentSky.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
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
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.accentSky)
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
        .background(palette.accentSky.opacity(0.09))
    }

    private func saveInlineComment(anchor: OrbitInlineCommentAnchor, scopeKey: String) {
        let trimmed = inlineCommentDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let draft = OrbitReviewCommentDraft(
            id: UUID().uuidString,
            path: anchor.path,
            side: anchor.side,
            lineNumber: anchor.lineNumber,
            startLine: anchor.lineNumber,
            endLine: anchor.lineNumber,
            code: anchor.code,
            comment: trimmed
        )
        var list = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
        list.append(draft)
        store.workbench.reviewCommentsByScopeKey[scopeKey] = list
        activeCommentAnchor = nil
        inlineCommentDraftText = ""
    }

    // MARK: - Side-by-Side Diff Renderer (Per-File Cached Hunks + Off-Main Builder for >1000 Lines)

    @ViewBuilder
    private func sideBySideDiffBody(
        file: FfiDiffFile,
        cacheKey key: String,
        identityKey: String,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: key) ?? [:]
        let cachedRows = renderCache.cachedSideBySideRows(forKey: key)

        Group {
            if cachedRows == nil && !file.lines.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Formatting side-by-side diff…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(16)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(cachedRows ?? []) { row in
                        if row.isHunkHeader {
                            if let header = row.headerText,
                               let hunk = hunksByHeaderIndex[row.sourceLineIndex] {
                                hunkHeaderRow(filePath: file.path, hunk: hunk, headerText: header, palette: palette)
                            } else {
                                Text(row.headerText ?? "")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.accentSky)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(palette.accentSky.opacity(0.08))
                            }
                        } else {
                            HStack(spacing: 0) {
                                sideCell(file: file, line: row.leftLine, isRight: false, palette: palette)
                                Rectangle()
                                    .fill(palette.hairline)
                                    .frame(width: 0.5)
                                sideCell(file: file, line: row.rightLine, isRight: true, palette: palette)
                            }
                        }
                    }
                }
                .id(identityKey)
                .padding(.vertical, 6)
            }
        }
        .task(id: "sbs::\(key)") {
            let needsRows = renderCache.cachedSideBySideRows(forKey: key) == nil
            let needsHunks = renderCache.cachedHunks(forKey: key) == nil
            guard needsRows || needsHunks else { return }
            let lines = file.lines
            if lines.count <= 1_000 {
                if needsHunks {
                    let parsed = OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
                    renderCache.storeHunks(parsed, forKey: key)
                }
                if needsRows {
                    renderCache.storeSideBySideRows(OrbitSideBySideDiffBuilder.buildRows(from: lines), forKey: key)
                }
                renderCacheRevision &+= 1
            } else {
                let worker = Task.detached(priority: .userInitiated) {
                    let parsedHunks: [OrbitDiffHunk]? = needsHunks
                        ? OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
                        : nil
                    let builtRows: [OrbitSideBySideDiffRow]? = needsRows
                        ? OrbitSideBySideDiffBuilder.buildRows(from: lines)
                        : nil
                    return (parsedHunks, builtRows)
                }
                let (parsedHunks, builtRows) = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                if let parsedHunks {
                    renderCache.storeHunks(parsedHunks, forKey: key)
                }
                if let builtRows {
                    renderCache.storeSideBySideRows(builtRows, forKey: key)
                }
                renderCacheRevision &+= 1
            }
        }
    }

    private func sideCell(file: FfiDiffFile, line: FfiDiffLine?, isRight: Bool, palette: OrbitPalette) -> some View {
        HStack(spacing: 6) {
            let lineNum = isRight ? line?.newLine : line?.oldLine
            Text(lineNum.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 32, alignment: .trailing)
            Text(line?.content ?? "")
                .font(.system(size: preferences.density.codeFontSize - 1, design: .monospaced))
                .foregroundStyle(line.map { lineForeground(for: $0.kind, palette: palette) } ?? palette.fgFaint)
                .lineLimit(wrapLines ? nil : 1)
                .textSelection(.enabled)
            Spacer(minLength: 4)
            if let line {
                Button {
                    let tag = lineNum.map { "L\($0)" } ?? ""
                    store.attachDiffQuoteToComposer(path: file.path, lineRange: tag, snippet: line.content)
                } label: {
                    Image(systemName: "text.quote")
                        .font(.system(size: 9))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Quote line to Composer"))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
        .background(line.map { lineBackground(for: $0.kind, palette: palette) } ?? Color.clear)
    }

    // MARK: - Empty State & Mutation Actions

    @ViewBuilder
    private func emptyDiffState(palette: OrbitPalette) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 22))
                .foregroundStyle(palette.direct)
            Text(
                reviewScope == .sessionTurns
                    ? OrbitL10n.tr("No files modified in this session yet")
                    : (showStaged ? OrbitL10n.tr("No staged changes") : OrbitL10n.tr("Working tree clean"))
            )
            .font(.system(size: 12.5))
            .foregroundStyle(palette.fgMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stagePaths(_ paths: [String]) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.stageGitPaths(paths, all: false)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func unstagePaths(_ paths: [String]) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.gitUnstagePaths(paths, all: false)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func stageAll() {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.stageGitPaths([], all: true)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func unstageAll() {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.gitUnstagePaths([], all: true)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func discardFile(path: String, includeUntracked: Bool) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.discardGitFiles([path], includeUntracked: includeUntracked)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func applyHunk(filePath: String, hunk: OrbitDiffHunk, reverse: Bool, cached: Bool) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            if await store.applyGitHunkPatch(filePath: filePath, hunk: hunk, reverse: reverse, cached: cached) {
                await store.refreshGitReview(staged: showStaged)
            }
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

    private func lineForeground(for kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.accentSky
        case .meta: return palette.fgMuted
        case .context: return palette.fgPrimary
        }
    }

    private func lineBackground(for kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added: return palette.added.opacity(0.10)
        case .removed: return palette.removed.opacity(0.10)
        case .hunkHeader: return palette.accentSky.opacity(0.08)
        case .meta, .context: return Color.clear
        }
    }
}

// MARK: - Hover-Aware Unified Diff Line Row (120Hz Leaf View)

private struct OrbitUnifiedDiffLineRow: View {
    let line: FfiDiffLine
    let prefix: String
    let codeFontSize: CGFloat
    let wrapLines: Bool
    let foreground: Color
    let background: Color
    let palette: OrbitPalette
    let onComment: () -> Void
    let onQuote: () -> Void
    let onAskBtw: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if line.kind != .meta {
                Button(action: onComment) {
                    Image(systemName: "plus")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(isHovered ? palette.accentSky : Color.clear)
                        .frame(width: 14, height: 14)
                        .background(isHovered ? palette.accentSky.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Add Inline Review Comment"))
            } else {
                Spacer().frame(width: 14)
            }

            Text(line.oldLine.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 30, alignment: .trailing)

            Text(line.newLine.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 30, alignment: .trailing)

            Text(prefix + line.content)
                .font(.system(size: codeFontSize, design: .monospaced))
                .foregroundStyle(foreground)
                .lineLimit(wrapLines ? nil : 1)
                .fixedSize(horizontal: !wrapLines, vertical: wrapLines)
                .textSelection(.enabled)

            Spacer(minLength: 8)

            if isHovered && line.kind != .meta {
                HStack(spacing: 4) {
                    Button(action: onQuote) {
                        Image(systemName: "text.quote")
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Quote to Composer"))

                    Button(action: onAskBtw) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Ask /btw about this line"))
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 1.5)
        .background(background)
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Isolated Collapsible Commit Drawer (Amend, Commit & Push, ⌘↵, ↑/↓ History Recall)

private struct OrbitMacReviewCommitFooter: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let wsKey: String
    @Binding var isMutating: Bool
    let showStaged: Bool
    let aheadCount: Int
    let onStageAll: () -> Void
    let onUnstageAll: () -> Void

    private enum CommitField: Hashable {
        case summary
        case body
    }

    @State private var isExpanded: Bool = true
    @State private var commitSummary: String = ""
    @State private var commitBody: String = ""
    @State private var showBodyEditor: Bool = false
    @State private var amendLastCommit: Bool = false
    @State private var pushAfterCommit: Bool = false
    @State private var isGeneratingMessage: Bool = false
    @State private var historyCursor: Int? = nil
    @FocusState private var focusedField: CommitField?

    var body: some View {
        let history = store.workbench.commitHistoryByWorkspaceKey[wsKey] ?? []

        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(OrbitL10n.tr("Commit"))
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(palette.fgSecondary)
                }
                .buttonStyle(.plain)

                Spacer()

                if !history.isEmpty && isExpanded {
                    HStack(spacing: 2) {
                        Button {
                            recallHistory(step: -1, history: history)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 9.5, weight: .semibold))
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.fgMuted)
                        .help(OrbitL10n.tr("Previous Commit Message (↑)"))

                        Button {
                            recallHistory(step: 1, history: history)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.fgMuted)
                        .help(OrbitL10n.tr("Next Commit Message (↓)"))
                    }
                }

                if showStaged {
                    Button(OrbitL10n.tr("Unstage All"), action: onUnstageAll)
                        .controlSize(.mini)
                        .disabled(isMutating)
                } else {
                    Button(OrbitL10n.tr("Stage All"), action: onStageAll)
                        .controlSize(.mini)
                        .disabled(isMutating)
                }

                if aheadCount > 0 {
                    Button {
                        isMutating = true
                        Task { @MainActor in
                            defer { isMutating = false }
                            _ = await store.gitPushCurrentBranch(setUpstream: true)
                        }
                    } label: {
                        Label("\(OrbitL10n.tr("Push")) ↑\(aheadCount)", systemImage: "arrow.up.circle")
                    }
                    .controlSize(.mini)
                    .disabled(isMutating)
                }
            }

            if isExpanded {
                HStack(spacing: 6) {
                    TextField(OrbitL10n.tr("Commit summary…"), text: $commitSummary)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                        .focused($focusedField, equals: .summary)
                        .onKeyPress(.upArrow) {
                            guard !history.isEmpty else { return .ignored }
                            recallHistory(step: -1, history: history)
                            return .handled
                        }
                        .onKeyPress(.downArrow) {
                            guard !history.isEmpty, historyCursor != nil else { return .ignored }
                            recallHistory(step: 1, history: history)
                            return .handled
                        }

                    Button {
                        showBodyEditor.toggle()
                    } label: {
                        Image(systemName: "text.alignleft")
                            .font(.system(size: 11))
                            .foregroundStyle(showBodyEditor ? palette.accentSky : palette.fgMuted)
                    }
                    .buttonStyle(.borderless)
                    .help(OrbitL10n.tr("Toggle Commit Description Body"))

                    Button {
                        guard !isGeneratingMessage else { return }
                        isGeneratingMessage = true
                        Task { @MainActor in
                            defer { isGeneratingMessage = false }
                            if let generated = await store.generateGitCommitMessage() {
                                applyCommitText(generated)
                            }
                        }
                    } label: {
                        if isGeneratingMessage {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(isMutating || isGeneratingMessage)
                    .help(OrbitL10n.tr("Generate Commit Message"))
                }

                if showBodyEditor {
                    TextEditor(text: $commitBody)
                        .font(.system(size: 11, design: .monospaced))
                        .focused($focusedField, equals: .body)
                        .frame(height: 54)
                        .padding(4)
                        .background(palette.code, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        )
                }

                HStack(spacing: 10) {
                    Toggle(OrbitL10n.tr("Amend"), isOn: $amendLastCommit)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))

                    Toggle(OrbitL10n.tr("Commit & Push"), isOn: $pushAfterCommit)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))

                    Spacer()

                    Button(pushAfterCommit ? OrbitL10n.tr("Commit & Push") : (amendLastCommit ? OrbitL10n.tr("Amend") : OrbitL10n.tr("Commit"))) {
                        commitNow()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(focusedField != nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    .disabled(isMutating || commitSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help(OrbitL10n.tr("Commit staged changes (⌘↵)"))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.drawer)
    }

    private func applyCommitText(_ full: String) {
        let normalized = full.replacingOccurrences(of: "\r\n", with: "\n")
        if let nlIdx = normalized.firstIndex(of: "\n") {
            commitSummary = String(normalized[..<nlIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(normalized[normalized.index(after: nlIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            commitBody = rest
            if !rest.isEmpty { showBodyEditor = true }
        } else {
            commitSummary = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            commitBody = ""
        }
    }

    private func recallHistory(step: Int, history: [String]) {
        guard !history.isEmpty else { return }
        if step < 0 {
            let nextIdx = historyCursor.map { max(0, $0 - 1) } ?? (history.count - 1)
            historyCursor = nextIdx
            applyCommitText(history[nextIdx])
        } else if let cur = historyCursor {
            if cur + 1 < history.count {
                historyCursor = cur + 1
                applyCommitText(history[cur + 1])
            } else {
                historyCursor = nil
                commitSummary = ""
                commitBody = ""
            }
        }
    }

    private func commitNow() {
        let head = commitSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !head.isEmpty else { return }
        let body = commitBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullMessage = body.isEmpty ? head : "\(head)\n\n\(body)"
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            if await store.gitCommitChanges(message: fullMessage, amend: amendLastCommit, pushAfter: pushAfterCommit) {
                commitSummary = ""
                commitBody = ""
                historyCursor = nil
                amendLastCommit = false
                await store.refreshGitReview(staged: showStaged)
            }
        }
    }
}

// MARK: - Stash Popover + Collapsible Rebase Onto Picker (`STASH-01`, `STASH-02`)

private struct OrbitMacGitStashAndRebasePopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var stashMessage: String = ""
    @State private var includeUntracked: Bool = true
    @State private var pendingDropRef: String?
    @State private var showRebaseSection: Bool = false
    @State private var rebaseTargetRef: String = ""
    @State private var isBusy: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let branches = store.workbench.activeGitBranches

        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Git Stashes"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            // Save / Push Stash Form
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField(OrbitL10n.tr("Optional stash message…"), text: $stashMessage)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                    Button(OrbitL10n.tr("Push")) {
                        isBusy = true
                        let msg = stashMessage
                        let untracked = includeUntracked
                        Task { @MainActor in
                            defer { isBusy = false }
                            await store.gitStashPush(message: msg, includeUntracked: untracked)
                            stashMessage = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
                Toggle(OrbitL10n.tr("Include untracked files"), isOn: $includeUntracked)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))
            }

            OrbitMacHairline()

            // Stashes List
            if store.activeGitStashes.isEmpty {
                Text(OrbitL10n.tr("No stashes saved"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.activeGitStashes, id: \.stashRef) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Text(entry.stashRef)
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.accentSky)
                                    if let branch = entry.branch, !branch.isEmpty {
                                        Text(branch)
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                    Spacer()
                                }
                                Text(entry.message)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(2)

                                HStack(spacing: 6) {
                                    Button(OrbitL10n.tr("Apply")) {
                                        isBusy = true
                                        Task { @MainActor in
                                            defer { isBusy = false }
                                            await store.gitStashPopOrApply(stashRef: entry.stashRef, drop: false, expectedOid: entry.oid)
                                        }
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Button(OrbitL10n.tr("Pop")) {
                                        isBusy = true
                                        Task { @MainActor in
                                            defer { isBusy = false }
                                            await store.gitStashPopOrApply(stashRef: entry.stashRef, drop: true, expectedOid: entry.oid)
                                        }
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Spacer()

                                    if pendingDropRef == entry.stashRef {
                                        Button(OrbitL10n.tr("Confirm Drop"), role: .destructive) {
                                            pendingDropRef = nil
                                            isBusy = true
                                            Task { @MainActor in
                                                defer { isBusy = false }
                                                await store.gitStashDrop(stashRef: entry.stashRef, expectedOid: entry.oid)
                                            }
                                        }
                                        .controlSize(.mini)
                                        Button(OrbitL10n.tr("Cancel")) {
                                            pendingDropRef = nil
                                        }
                                        .controlSize(.mini)
                                    } else {
                                        Button(OrbitL10n.tr("Drop"), role: .destructive) {
                                            pendingDropRef = entry.stashRef
                                        }
                                        .controlSize(.mini)
                                        .disabled(isBusy)
                                    }
                                }
                            }
                            .padding(8)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 190)
            }

            OrbitMacHairline()

            // Collapsible Rebase Onto Section (`STASH-02`)
            DisclosureGroup(OrbitL10n.tr("Rebase Onto…"), isExpanded: $showRebaseSection) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("Target branch or ref (e.g. origin/main)"), text: $rebaseTargetRef)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                        Button(OrbitL10n.tr("Rebase")) {
                            let target = rebaseTargetRef.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !target.isEmpty else { return }
                            isBusy = true
                            Task { @MainActor in
                                defer { isBusy = false }
                                await store.gitRebaseOnto(baseRef: target)
                                onDismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isBusy || rebaseTargetRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !branches.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(branches.filter { !$0.isCurrent }.prefix(8), id: \.name) { branch in
                                    Button(branch.name) {
                                        rebaseTargetRef = branch.name
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 6)
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(palette.fgSecondary)
        }
        .padding(12)
        .frame(width: 340)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }
}

// MARK: - PR Status Bar (`PR-01`)

private struct OrbitMacGitPrStatusBarView: View {
    @Bindable var store: OrbitMacAppStore
    let prStatus: GitPrStatus
    let palette: OrbitPalette

    @State private var showChecksDrawer: Bool = false
    @State private var showCommentsDrawer: Bool = false

    var body: some View {
        let summary = OrbitReviewAdapters.toPrStatusSummary(prStatus)
        let unresolvedComments = OrbitGitCollabLogic.getUnresolvedPrComments(summary)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(prStatus.isDraft ? palette.fgMuted : palette.direct)

                Button {
                    if let rawUrl = prStatus.url,
                       let url = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(rawUrl) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let number = prStatus.number {
                            Text("#\(number)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(palette.accentSky)
                        }
                        Text(prStatus.title ?? OrbitL10n.tr("Pull Request"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)

                if prStatus.isDraft {
                    Text(OrbitL10n.tr("Draft"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.subtleFill, in: Capsule())
                }

                Spacer(minLength: 4)

                // CI Checks Pill
                if !prStatus.checks.isEmpty {
                    let ciColor: Color = prStatus.failingChecks > 0
                        ? palette.danger
                        : (prStatus.pendingChecks > 0 ? palette.warning : palette.direct)
                    let ciIcon = prStatus.failingChecks > 0
                        ? "xmark.circle.fill"
                        : (prStatus.pendingChecks > 0 ? "clock.fill" : "checkmark.circle.fill")

                    Button {
                        showChecksDrawer.toggle()
                        if showChecksDrawer { showCommentsDrawer = false }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: ciIcon)
                                .font(.system(size: 10))
                            Text("\(prStatus.passingChecks)/\(prStatus.checks.count)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(ciColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ciColor.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // Unresolved Review Comments Pill
                if !unresolvedComments.isEmpty {
                    Button {
                        showCommentsDrawer.toggle()
                        if showCommentsDrawer { showChecksDrawer = false }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "text.bubble.fill")
                                .font(.system(size: 9.5))
                            Text("\(unresolvedComments.count)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSky.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if showChecksDrawer {
                VStack(alignment: .leading, spacing: 4) {
                    if prStatus.failingChecks > 0 {
                        HStack {
                            Text(OrbitL10n.fmt("%d failing check(s)", prStatus.failingChecks))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.danger)
                            Spacer()
                            Button(OrbitL10n.tr("Fix Failing CI")) {
                                let prompt = OrbitGitCollabLogic.formatFixFailingCiPrompt(summary)
                                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                    }

                    ForEach(prStatus.checks, id: \.name) { check in
                        HStack(spacing: 6) {
                            Image(systemName: checkIcon(check.state))
                                .font(.system(size: 10))
                                .foregroundStyle(checkColor(check.state, palette: palette))
                            Text(check.name)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Spacer()
                            if let details = check.detailsUrl,
                               let url = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(details) {
                                Button(OrbitL10n.tr("Logs")) {
                                    NSWorkspace.shared.open(url)
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                .padding(8)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7))
            }

            if showCommentsDrawer {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.fmt("%d unresolved review comment(s)", unresolvedComments.count))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Button(OrbitL10n.tr("Fix Review Comments")) {
                            let prompt = OrbitGitCollabLogic.formatFixReviewCommentsPrompt(summary)
                            store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }

                    ForEach(Array(unresolvedComments.prefix(8).enumerated()), id: \.offset) { _, comment in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text("@\(comment.author)")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.accentSky)
                                if let path = comment.path, !path.isEmpty {
                                    Button {
                                        store.openFileAtLocation(path: path, line: comment.startLine ?? comment.line, endLine: comment.line)
                                    } label: {
                                        Text(OrbitGitCollabLogic.formatPathLineRange(path: path, startLine: comment.startLine ?? comment.line, endLine: comment.line))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .underline()
                                    }
                                    .buttonStyle(.plain)
                                }
                                Spacer()
                            }
                            Text(comment.body)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(3)
                        }
                        .padding(6)
                        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(8)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.elevated.opacity(0.65))
    }

    private func checkIcon(_ state: GitCiCheckState) -> String {
        switch state {
        case .passing: return "checkmark.circle.fill"
        case .failing: return "xmark.circle.fill"
        case .pending: return "clock.fill"
        case .neutral: return "minus.circle"
        }
    }

    private func checkColor(_ state: GitCiCheckState, palette: OrbitPalette) -> Color {
        switch state {
        case .passing: return palette.direct
        case .failing: return palette.danger
        case .pending: return palette.warning
        case .neutral: return palette.fgMuted
        }
    }
}

// MARK: - Create Pull Request Sheet (`PR-02`)

private struct OrbitMacCreatePrSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let currentBranch: String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @State private var baseBranch: String = ""
    @State private var isDraft: Bool = false
    @State private var isSubmitting: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let branches = store.workbench.activeGitBranches

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "arrow.triangle.pull")
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Create Pull Request"))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if let currentBranch {
                    Text(currentBranch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Title"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Pull request title"), text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Base Branch (optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                HStack(spacing: 6) {
                    TextField("main", text: $baseBranch)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    if !branches.isEmpty {
                        Menu(OrbitL10n.tr("Pick")) {
                            ForEach(branches.filter { !$0.isCurrent }.prefix(15), id: \.name) { branch in
                                Button(branch.name) { baseBranch = branch.name }
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Description"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextEditor(text: $bodyText)
                    .font(.system(size: 12))
                    .frame(minHeight: 130)
                    .padding(4)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
            }

            Toggle(OrbitL10n.tr("Create as Draft PR"), isOn: $isDraft)
                .toggleStyle(.checkbox)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(OrbitL10n.tr("Create PR")) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(isSubmitting || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480)
        .onAppear {
            if title.isEmpty {
                title = OrbitGitCollabLogic.deriveDefaultPrTitle(branch: currentBranch)
            }
            Task { @MainActor in
                _ = await store.fetchGitBranches()
            }
        }
    }

    private func submit() {
        isSubmitting = true
        let resolvedBase = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { isSubmitting = false }
            if await store.createPullRequest(
                title: title,
                body: bodyText,
                baseBranch: resolvedBase.isEmpty ? nil : resolvedBase,
                draft: isDraft
            ) {
                dismiss()
            }
        }
    }
}

// MARK: - 3-Way Git Conflict Resolver Sheet (`CONF-02`)

private struct OrbitMacGitConflictResolverSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedPath: String?
    @State private var manualEditingBlockIndex: UInt32?
    @State private var manualBlockText: String = ""
    @State private var isMutating: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let conflicts = store.activeGitConflicts
        let activeFile = conflicts.first(where: { $0.path == selectedPath }) ?? conflicts.first
        let rebase = store.workbench.activeGitRebaseStatus

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.danger)
                Text(OrbitL10n.tr("3-Way Conflict Resolver"))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(OrbitL10n.fmt("%d conflicted file(s)", conflicts.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(14)

            OrbitMacHairline()

            if conflicts.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("All merge conflicts resolved!"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    // Left Conflicted Files List
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(conflicts, id: \.path) { file in
                                let isSelected = file.path == activeFile?.path
                                Button {
                                    selectedPath = file.path
                                    manualEditingBlockIndex = nil
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(OrbitPathLogic.basename(file.path))
                                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            Text(file.isBinary ? OrbitL10n.tr("Binary") : OrbitL10n.fmt("%d block(s)", file.totalBlocks))
                                                .font(.system(size: 10))
                                                .foregroundStyle(palette.fgMuted)
                                        }
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(isSelected ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                    }
                    .frame(width: 210)
                    .background(palette.drawer)

                    OrbitMacHairline(axis: .vertical)

                    // Right 3-Way Blocks View
                    if let file = activeFile {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                Text(file.path)
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                Spacer()
                                Button(OrbitL10n.tr("Accept All Ours")) {
                                    resolve(file: file, blockIndex: nil, resolution: .ours)
                                }
                                .controlSize(.small)
                                .disabled(isMutating)

                                Button(OrbitL10n.tr("Accept All Theirs")) {
                                    resolve(file: file, blockIndex: nil, resolution: .theirs)
                                }
                                .controlSize(.small)
                                .disabled(isMutating)
                            }
                            .padding(10)
                            .background(palette.elevated)

                            OrbitMacHairline()

                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    if file.isBinary {
                                        Text(OrbitL10n.tr("Binary conflict — choose Accept All Ours or Accept All Theirs above."))
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.fgMuted)
                                            .padding(12)
                                    } else {
                                        ForEach(file.blocks, id: \.index) { block in
                                            conflictBlockCard(file: file, block: block, palette: palette)
                                        }
                                    }
                                }
                                .padding(12)
                            }
                            .background(palette.code)
                        }
                    }
                }
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if rebase?.inProgress == true {
                    Button(OrbitL10n.tr("Abort Rebase"), role: .destructive) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: true)
                            dismiss()
                        }
                    }
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Continue Rebase")) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: false)
                            if store.activeGitConflicts.isEmpty {
                                dismiss()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!conflicts.isEmpty || isMutating)
                }
                Spacer()
                Button(OrbitL10n.tr("Done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 820, height: 560)
        .onAppear {
            if selectedPath == nil {
                selectedPath = store.activeGitConflicts.first?.path
            }
        }
    }

    @ViewBuilder
    private func conflictBlockCard(
        file: GitConflictFile,
        block: GitConflictBlock,
        palette: OrbitPalette
    ) -> some View {
        let isEditingManually = manualEditingBlockIndex == block.index

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Conflict #\(block.index + 1) · L\(block.startLine)–L\(block.endLine)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                Button(OrbitL10n.tr("Accept Ours")) {
                    resolve(file: file, blockIndex: block.index, resolution: .ours)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(OrbitL10n.tr("Accept Theirs")) {
                    resolve(file: file, blockIndex: block.index, resolution: .theirs)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(OrbitL10n.tr("Accept Both")) {
                    resolve(file: file, blockIndex: block.index, resolution: .both)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(isEditingManually ? OrbitL10n.tr("Cancel Edit") : OrbitL10n.tr("Edit Manually")) {
                    if isEditingManually {
                        manualEditingBlockIndex = nil
                    } else {
                        manualEditingBlockIndex = block.index
                        manualBlockText = block.ours + (block.theirs.isEmpty ? "" : "\n" + block.theirs)
                    }
                }
                .controlSize(.mini)
            }

            if !block.contextBefore.isEmpty {
                Text(block.contextBefore.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if isEditingManually {
                VStack(alignment: .trailing, spacing: 6) {
                    TextEditor(text: $manualBlockText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(minHeight: 110)
                        .padding(4)
                        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(palette.accentSky, lineWidth: 1)
                        )
                    Button(OrbitL10n.tr("Save Resolution")) {
                        let resolvedText = manualBlockText
                        manualEditingBlockIndex = nil
                        resolve(file: file, blockIndex: block.index, resolution: .manualContent(content: resolvedText))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isMutating)
                }
            } else {
                // Ours (Green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OURS (\(block.oursLabel))")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.added)
                    Text(block.ours.isEmpty ? "(empty)" : block.ours)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.added.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))

                // Optional Base (diff3)
                if let base = block.base {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("BASE (\(block.baseLabel ?? "ancestor"))")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                        Text(base.isEmpty ? "(empty)" : base)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                }

                // Theirs (Sky)
                VStack(alignment: .leading, spacing: 2) {
                    Text("THEIRS (\(block.theirsLabel))")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                    Text(block.theirs.isEmpty ? "(empty)" : block.theirs)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.accentSky.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
            }

            if !block.contextAfter.isEmpty {
                Text(block.contextAfter.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func resolve(file: GitConflictFile, blockIndex: UInt32?, resolution: GitConflictResolution) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await store.resolveGitConflictBlock(
                path: file.path,
                blockIndex: blockIndex,
                resolution: resolution,
                autoStage: true,
                expectedSha256: file.contentSha256
            )
        }
    }
}

// MARK: - Orbit Patrol Report Panel (`PATROL-01`)

private struct OrbitMacPatrolReportPanelView: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let report: OrbitPatrolReport?
    let metadata: OrbitPatrolRunMetadata?
    let isRunning: Bool
    let onJumpToFileLine: (String, Int, Int) -> Void
    let onClose: () -> Void

    @State private var selectedSeverity: OrbitPatrolSeverity? = nil
    @State private var filterQuery: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Orbit Patrol Report"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)

                if let report {
                    let verdict = OrbitPatrolReportModel.computeVerdict(report)
                    verdictBadge(verdict)
                }

                Spacer()

                Button {
                    Task { @MainActor in
                        _ = await store.runPrPatrolAndStoreReport()
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9))
                        }
                        Text(report == nil ? OrbitL10n.tr("Run Patrol") : OrbitL10n.tr("Re-run"))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .controlSize(.small)
                .disabled(isRunning)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }

            if isRunning && report == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Analyzing diff for security, correctness, and concurrency risks…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 6)
            } else if let report {
                let counts = OrbitPatrolReportModel.countBySeverity(report.findings)
                let actionable = report.findings.filter { $0.severity == .p0 || $0.severity == .p1 }
                let visibleFindings = OrbitPatrolReportModel.filterFindings(
                    report.findings,
                    severities: selectedSeverity.map { [$0] },
                    query: filterQuery
                )

                // Summary + Filter Pills + Batch Fix
                HStack(spacing: 6) {
                    severityFilterPill(label: "\(OrbitL10n.tr("All")) (\(counts.total))", severity: nil)
                    severityFilterPill(label: "P0 Critical (\(counts.p0))", severity: .p0)
                    severityFilterPill(label: "P1 High (\(counts.p1))", severity: .p1)
                    severityFilterPill(label: "P2 Medium (\(counts.p2))", severity: .p2)

                    Spacer(minLength: 4)

                    if !actionable.isEmpty {
                        Button(OrbitL10n.fmt("Fix All (%d)", actionable.count)) {
                            let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(findings: actionable, report: report)
                            store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }

                // Metadata strip
                HStack(spacing: 8) {
                    Text("\(report.baseRef.prefix(8))..\(report.headRef.prefix(8))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                    if let metadata {
                        Text("· \(metadata.filesReviewed) \(OrbitL10n.tr("files")) · \(metadata.droppedFalsePositives) \(OrbitL10n.tr("filtered"))")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgFaint)
                    }
                    Text("· \(OrbitPatrolReportModel.formatDuration(report.durationMs))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                    Spacer()
                }

                if visibleFindings.isEmpty {
                    Text(report.findings.isEmpty ? OrbitL10n.tr("No issues detected — changes look clean.") : OrbitL10n.tr("No findings match the active severity filter."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.vertical, 4)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(visibleFindings) { finding in
                                findingCard(finding)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            } else {
                Text(OrbitL10n.tr("Run Orbit Patrol to inspect your branch changes for bugs, security risks, and regressions."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(10)
        .background(palette.elevated.opacity(0.85))
    }

    @ViewBuilder
    private func verdictBadge(_ verdict: OrbitPatrolVerdict) -> some View {
        let (label, color): (String, Color) = {
            switch verdict {
            case .clean: return (OrbitL10n.tr("Clean"), palette.direct)
            case .needsReview: return (OrbitL10n.tr("Needs Review"), palette.warning)
            case .blocked: return (OrbitL10n.tr("Blocked"), palette.danger)
            }
        }()
        Text(label)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }

    @ViewBuilder
    private func severityFilterPill(label: String, severity: OrbitPatrolSeverity?) -> some View {
        let isSelected = selectedSeverity == severity
        Button(label) {
            selectedSeverity = severity
        }
        .buttonStyle(.plain)
        .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(isSelected ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: Capsule())
    }

    @ViewBuilder
    private func findingCard(_ finding: OrbitPatrolFinding) -> some View {
        let sevColor: Color = {
            switch finding.severity {
            case .p0: return palette.danger
            case .p1: return palette.warning
            case .p2: return palette.accentSky
            }
        }()
        let sevLabel: String = {
            switch finding.severity {
            case .p0: return "P0 · Critical"
            case .p1: return "P1 · High"
            case .p2: return "P2 · Medium"
            }
        }()

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(sevLabel)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(sevColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(sevColor.opacity(0.14), in: Capsule())

                Text(finding.category.displayLabel)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.subtleFill, in: Capsule())

                Button {
                    onJumpToFileLine(finding.filePath, finding.startLine, finding.endLine)
                } label: {
                    Text(OrbitPatrolReportModel.formatLocation(finding))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                        .underline()
                        .lineLimit(1)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(OrbitL10n.tr("Send to Agent to Fix")) {
                    let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(finding: finding)
                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                }
                .controlSize(.mini)
            }

            Text(finding.title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            if !finding.summary.isEmpty {
                Text(finding.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
            }

            if !finding.suggestedFix.isEmpty {
                Text("\(OrbitL10n.tr("Fix:") ) \(finding.suggestedFix)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(sevColor.opacity(0.28), lineWidth: 0.5)
        )
    }
}
