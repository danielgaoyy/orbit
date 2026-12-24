import AppKit
import Foundation
import SwiftUI

// MARK: - Main Body Routing, Memoized Find Viewport, Single & Stacked Diff Containers

extension OrbitMacReviewWorkbenchView {

    @ViewBuilder
    func mainBodyContent(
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
                review: review,
                inspectorWidth: inspectorWidth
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

    @ViewBuilder
    func diffViewportArea(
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
        let findMatches = showFindBar ? cachedFindMatches : []
        let clampedMatchIndex = findMatches.isEmpty ? 0 : min(max(activeFindMatchIndex, 0), findMatches.count - 1)
        let activeFindMatch = findMatches.indices.contains(clampedMatchIndex) ? findMatches[clampedMatchIndex] : nil
        let findMatchesByFileLine = showFindBar ? cachedFindMatchesByFileLine : [:]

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
                            palette: palette,
                            onStepHunk: { delta in
                                stepHunkOrFile(
                                    delta: delta,
                                    files: filteredFiles,
                                    activeDiffFile: activeDiffFile,
                                    review: review,
                                    scrollProxy: scrollProxy
                                )
                            }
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
                            jumpToFindMatch(
                                findMatches[next],
                                files: filteredFiles,
                                review: review,
                                scrollProxy: scrollProxy
                            )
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
            .onChange(of: cachedFindMatches) { _, updated in
                activeFindMatchIndex = 0
                if showFindBar, let first = updated.first {
                    jumpToFindMatch(
                        first,
                        files: filteredFiles,
                        review: review,
                        scrollProxy: scrollProxy
                    )
                }
            }
        }
    }

    private func jumpToFindMatch(
        _ match: OrbitDiffFindMatch,
        files: [FfiDiffFile],
        review: FfiGitReview?,
        scrollProxy: ScrollViewProxy
    ) {
        let wasCollapsed = showAllFiles && collapsedFilePaths.contains(match.filePath)
        if wasCollapsed {
            collapsedFilePaths.remove(match.filePath)
        }
        var didBuildRows = false
        if let targetFile = files.first(where: { $0.path == match.filePath }) {
            let key = fileCacheKey(for: targetFile, review: review)
            if preferences.diffLayoutMode == .split,
               renderCache.cachedSideBySideRows(forKey: key) == nil
            {
                _ = renderCache.ensureSideBySideRows(for: targetFile, key: key)
                renderCacheRevision &+= 1
                didBuildRows = true
            }
            scheduleDiffArtifactsPrewarm(
                for: targetFile.lines,
                cacheKey: key,
                includeSideBySide: preferences.diffLayoutMode == .split
            )
        }
        let anchorId = match.rowAnchorId
        let scrollNow = {
            if !showAllFiles && preferences.diffLayoutMode != .split {
                nativeDiffScrollNonce &+= 1
                nativeDiffScrollTarget = OrbitNativeDiffScrollTarget(
                    anchorId: anchorId,
                    nonce: nativeDiffScrollNonce
                )
            } else if reduceMotion {
                scrollProxy.scrollTo(anchorId, anchor: .center)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    scrollProxy.scrollTo(anchorId, anchor: .center)
                }
            }
        }
        if wasCollapsed || didBuildRows {
            scrollProxy.scrollTo(OrbitDiffFindLogic.fileHeaderAnchorId(filePath: match.filePath), anchor: .top)
            DispatchQueue.main.async {
                scrollNow()
            }
        } else {
            scrollNow()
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
            let wasCollapsed = collapsedFilePaths.remove(target.filePath) != nil
            var didBuildRows = false
            if let targetFile = files.first(where: { $0.path == target.filePath }) {
                let key = fileCacheKey(for: targetFile, review: review)
                if isSplit, renderCache.cachedSideBySideRows(forKey: key) == nil {
                    _ = renderCache.ensureSideBySideRows(for: targetFile, key: key)
                    renderCacheRevision &+= 1
                    didBuildRows = true
                }
                scheduleDiffArtifactsPrewarm(
                    for: targetFile.lines,
                    cacheKey: key,
                    includeSideBySide: isSplit
                )
            }
            let scrollNow = {
                if reduceMotion {
                    scrollProxy.scrollTo(target.anchorId, anchor: .top)
                } else {
                    withAnimation(.easeOut(duration: 0.16)) {
                        scrollProxy.scrollTo(target.anchorId, anchor: .top)
                    }
                }
            }
            if wasCollapsed || didBuildRows {
                scrollProxy.scrollTo(OrbitDiffFindLogic.fileHeaderAnchorId(filePath: target.filePath), anchor: .top)
                DispatchQueue.main.async {
                    scrollNow()
                }
            } else {
                scrollNow()
            }
        } else if let currentFile = activeDiffFile {
            var rowsByPath: [String: [OrbitSideBySideDiffRow]] = [:]
            if isSplit {
                let key = fileCacheKey(for: currentFile, review: review)
                rowsByPath[currentFile.path] = renderCache.ensureSideBySideRows(for: currentFile, key: key)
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
            if !isSplit {
                nativeDiffScrollNonce &+= 1
                nativeDiffScrollTarget = OrbitNativeDiffScrollTarget(
                    anchorId: target.anchorId,
                    nonce: nativeDiffScrollNonce
                )
            } else if reduceMotion {
                scrollProxy.scrollTo(target.anchorId, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    scrollProxy.scrollTo(target.anchorId, anchor: .top)
                }
            }
        }
    }

    // MARK: - Single File & Stacked All-Files Diff Views

    func fileCacheKey(for file: FfiDiffFile, review: FfiGitReview?) -> String {
        let rev = review?.diffRevision ?? 0
        return "\(review?.hostId ?? "")::\(review?.cwd ?? "")::\(file.path)::\(rev)::\(file.lines.count)::\(file.additions)::\(file.deletions)::\(showStaged ? 1 : 0)::\(reviewScope.rawValue)"
    }

    func fileTextCacheKey(for file: FfiDiffFile, wsKey: String, review: FfiGitReview?) -> String {
        "\(wsKey)::\(file.path)::\(review?.diffRevision ?? 0)"
    }

    @ViewBuilder
    func singleFileDiffView(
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
        palette: OrbitPalette,
        onStepHunk: ((Int) -> Void)? = nil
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

        if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
            OrbitReviewSideBySideScrollContainer(
                resetKey: "\(scopeKey)::\(file.path)::\(wrapLines ? 1 : 0)",
                isSplit: isSplit,
                wrapLines: wrapLines,
                needsOuterHorizontalScroll: needsOuterHorizontalScroll,
                maxOverflow: maxOverflow,
                columnWidth: columnWidth,
                palette: palette
            ) { _ in
                untrackedPlaceholderRow(scope: scope, wsKey: wsKey, file: file, palette: palette)
            }
        } else if !isSplit {
            nativeUnifiedDiffTableBody(
                scope: scope,
                file: file,
                review: review,
                wsKey: wsKey,
                cacheKey: cacheKey,
                scopeKey: scopeKey,
                commentsByLineKey: commentsByLineKey,
                patrolFindings: patrolFindings,
                findMatchesByFileLine: findMatchesByFileLine,
                activeFindMatchId: activeFindMatchId,
                palette: palette,
                onStepHunk: onStepHunk
            )
        } else {
            OrbitReviewSideBySideScrollContainer(
                resetKey: "\(scopeKey)::\(file.path)::\(wrapLines ? 1 : 0)",
                isSplit: isSplit,
                wrapLines: wrapLines,
                needsOuterHorizontalScroll: needsOuterHorizontalScroll,
                maxOverflow: maxOverflow,
                columnWidth: columnWidth,
                palette: palette
            ) { clampedOffset in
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
                    horizontalOffset: clampedOffset,
                    palette: palette
                )
            }
        }
    }

    @ViewBuilder
    func stackedAllFilesDiffView(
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

        OrbitReviewSideBySideScrollContainer(
            resetKey: "\(scopeKey)::all::\(wrapLines ? 1 : 0)",
            isSplit: isSplit,
            wrapLines: wrapLines,
            needsOuterHorizontalScroll: needsOuterHorizontalScroll,
            maxOverflow: maxOverflow,
            columnWidth: columnWidth,
            palette: palette
        ) { clampedOffset in
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(files, id: \.path) { file in
                    let cacheKey = fileCacheKey(for: file, review: review)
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
                    .onAppear {
                        if !isCollapsed && !file.lines.isEmpty {
                            scheduleDiffArtifactsPrewarm(for: file.lines, cacheKey: cacheKey, includeSideBySide: isSplit)
                        }
                    }
                    .onChange(of: "\(isCollapsed ? 1 : 0)|\(isSplit ? 1 : 0)|\(cacheKey)") { _, _ in
                        if !isCollapsed && !file.lines.isEmpty {
                            scheduleDiffArtifactsPrewarm(for: file.lines, cacheKey: cacheKey, includeSideBySide: isSplit)
                        }
                    }

                    OrbitMacHairline()

                    if !isCollapsed {
                        if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
                            untrackedPlaceholderRow(scope: scope, wsKey: wsKey, file: file, palette: palette)
                        } else if !isSplit {
                            Color.clear.frame(height: 6)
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
                                palette: palette,
                                embedDirectlyInParentLazyStack: true
                            )
                            Color.clear.frame(height: 6)
                        } else {
                            Color.clear.frame(height: 6)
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
                                horizontalOffset: clampedOffset,
                                palette: palette,
                                embedDirectlyInParentLazyStack: true
                            )
                            Color.clear.frame(height: 6)
                        }
                        OrbitMacHairline()
                    }
                }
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
                systemName: isViewed ? "checkmark.circle.fill" : "checkmark.circle",
                help: isViewed ? OrbitL10n.tr("Marked as viewed") : OrbitL10n.tr("Mark file as viewed"),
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
                    OrbitReviewHeaderCapsuleButton(
                        title: OrbitL10n.tr("Unstage"),
                        isDisabled: isMutating,
                        palette: palette
                    ) {
                        unstagePaths(scope: scope, paths: [file.path])
                    }
                } else {
                    OrbitReviewHeaderCapsuleButton(
                        title: OrbitL10n.tr("Stage"),
                        isDisabled: isMutating,
                        palette: palette
                    ) {
                        stagePaths(scope: scope, paths: [file.path])
                    }

                    OrbitInspectorIconButton(
                        systemName: "arrow.uturn.backward",
                        help: OrbitL10n.tr("Discard file changes"),
                        isDisabled: isMutating,
                        hoverTint: palette.danger,
                        palette: palette
                    ) {
                        pendingDiscardFile = (path: file.path, isUntracked: isUntracked)
                    }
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
                OrbitMacActivitySpinner(.compact)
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
}

// MARK: - Isolated Side-by-Side Horizontal Scroll Container (Zero 120Hz Root View Invalidations)

private struct OrbitReviewSideBySideScrollContainer<Content: View>: View {
    let resetKey: String
    let isSplit: Bool
    let wrapLines: Bool
    let needsOuterHorizontalScroll: Bool
    let maxOverflow: CGFloat
    let columnWidth: CGFloat
    let palette: OrbitPalette
    @ViewBuilder let content: (CGFloat) -> Content

    @State private var horizontalOffset: CGFloat = 0

    var body: some View {
        let clampedOffset: CGFloat = (isSplit && !wrapLines)
            ? min(maxOverflow, max(0, horizontalOffset))
            : 0

        VStack(spacing: 0) {
            ScrollView(needsOuterHorizontalScroll ? [.vertical, .horizontal] : [.vertical]) {
                content(clampedOffset)
            }
            .background(palette.canvas)

            if isSplit && !wrapLines && maxOverflow > 0 {
                OrbitMacHairline()
                horizontalScrollbar
            }
        }
        .onChange(of: resetKey) { _, _ in
            if horizontalOffset != 0 {
                horizontalOffset = 0
            }
        }
    }

    private var horizontalScrollbar: some View {
        GeometryReader { geo in
            let trackWidth = max(40, geo.size.width - 16)
            let totalSpan = max(columnWidth, columnWidth + maxOverflow)
            let thumbWidth = max(32, trackWidth * (columnWidth / totalSpan))
            let travel = max(1, trackWidth - thumbWidth)
            let fraction = maxOverflow > 0 ? min(1, max(0, horizontalOffset / maxOverflow)) : 0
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
                        horizontalOffset = (localX / travel) * maxOverflow
                    }
            )
        }
        .frame(height: 16)
        .background(palette.drawer)
    }
}
