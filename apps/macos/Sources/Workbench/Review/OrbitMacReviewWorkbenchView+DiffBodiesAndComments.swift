import AppKit
import Foundation
import SwiftUI

// MARK: - Off-Main Diff Artifacts (`<= 120` Sync Threshold), Unified/Split Bodies, Comments & Scoped Git Actions

extension OrbitMacReviewWorkbenchView {

    func scheduleDiffArtifactsPrewarm(for lines: [FfiDiffLine], cacheKey: String, includeSideBySide: Bool) {
        let needsHunks = renderCache.cachedHunks(forKey: cacheKey) == nil
        let needsIntraline = renderCache.cachedIntralineSpans(forKey: cacheKey) == nil
        let needsSbs = includeSideBySide && renderCache.cachedSideBySideRows(forKey: cacheKey) == nil
        let needsMaxChars = renderCache.cachedMaxLineChars(forKey: cacheKey) == nil
        guard needsHunks || needsIntraline || needsSbs || needsMaxChars else { return }
        Task { @MainActor in
            await ensureDiffArtifactsCached(
                for: lines,
                cacheKey: cacheKey,
                includeSideBySide: includeSideBySide
            )
        }
    }

    func ensureDiffArtifactsCached(for lines: [FfiDiffLine], cacheKey: String, includeSideBySide: Bool) async {
        let needsHunks = renderCache.cachedHunks(forKey: cacheKey) == nil
        let needsIntraline = renderCache.cachedIntralineSpans(forKey: cacheKey) == nil
        let needsSbs = includeSideBySide && renderCache.cachedSideBySideRows(forKey: cacheKey) == nil
        let needsMaxChars = renderCache.cachedMaxLineChars(forKey: cacheKey) == nil
        guard needsHunks || needsIntraline || needsSbs || needsMaxChars else { return }

        let inFlightKey = "\(cacheKey)|\(includeSideBySide ? 1 : 0)"
        guard renderCache.beginArtifactBuild(forKey: inFlightKey) else { return }
        defer { renderCache.endArtifactBuild(forKey: inFlightKey) }

        // Keep synchronous main-thread work strictly bounded (`<= 120` lines); offload larger diffs via `Task.detached`.
        if lines.count <= 120 {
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
                OrbitMacActivitySpinner(.inline)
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

    // MARK: - Native AppKit NSTableView Single-File Unified Diff Body (120Hz Recycled Cells)

    @ViewBuilder
    func nativeUnifiedDiffTableBody(
        scope: OrbitInspectorTabScopeContext,
        file: FfiDiffFile,
        review: FfiGitReview?,
        wsKey: String,
        cacheKey: String,
        scopeKey: String,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        palette: OrbitPalette,
        onStepHunk: ((Int) -> Void)? = nil
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: cacheKey) ?? [:]
        let gapsByHeaderIndex = renderCache.cachedGaps(forKey: cacheKey)
        let intralineByLineIndex = renderCache.cachedIntralineSpans(forKey: cacheKey) ?? [:]
        let patrolByLineIndex = renderCache.patrolByLineIndex(forFileKey: cacheKey, findings: patrolFindings, file: file)
        let fileExt = (file.path as NSString).pathExtension
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)
        let fullFileLines = renderCache.cachedWorkspaceFileLines(forKey: textKey) ?? []
        let codeSize = diffCodeFontSize
        let maxChars = renderCache.cachedMaxLineChars(forKey: cacheKey) ?? 80

        let builtRows: [OrbitNativeDiffTableRow] = {
            var out: [OrbitNativeDiffTableRow] = []
            out.reserveCapacity(file.lines.count + 16)
            for idx in file.lines.indices {
                let line = file.lines[idx]
                if OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(line) {
                    continue
                }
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
                            out.append(.contextGap(
                                id: "gap-lead::\(gapId)::\(remaining)",
                                gap: gap,
                                gapId: gapId,
                                remainingHidden: remaining,
                                isLoading: loadingGapIds.contains(gapId)
                            ))
                        }
                        for (rOffset, ctxLine) in revealedLines.enumerated() {
                            let stableLineKey = Int(ctxLine.newLine ?? UInt32(rOffset))
                            let syntheticIdx = -(gap.hunkIndex * 100_000 + stableLineKey + 1)
                            let lazySpec = OrbitNativeDiffLazyStyleSpec(
                                renderCache: renderCache,
                                fileCacheKey: "\(cacheKey)::ctx::\(gap.hunkIndex)",
                                cacheLineIndex: stableLineKey,
                                fileExtension: fileExt,
                                stylePrefix: "",
                                intralineSpans: [],
                                findMatches: [],
                                activeFindMatchId: nil,
                                codeFontSize: codeSize,
                                palette: palette
                            )
                            out.append(.codeLine(
                                id: "ctx::\(gap.hunkIndex)::\(stableLineKey)",
                                anchorId: "ctx::\(gap.hunkIndex)::\(stableLineKey)",
                                lineIndex: syntheticIdx,
                                line: ctxLine,
                                prefix: " ",
                                attributed: nil,
                                lazyStyle: lazySpec,
                                isSelectedForComment: false,
                                isActiveFindMatch: false,
                                isExpandedContext: true
                            ))
                        }
                        if !gap.isLeadingGap && remaining > 0 {
                            out.append(.contextGap(
                                id: "gap-trail::\(gapId)::\(remaining)",
                                gap: gap,
                                gapId: gapId,
                                remainingHidden: remaining,
                                isLoading: loadingGapIds.contains(gapId)
                            ))
                        }
                    }

                    let hunk = hunksByHeaderIndex[idx]
                    let anchorId = OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx)
                    out.append(.hunkHeader(
                        id: anchorId,
                        anchorId: anchorId,
                        hunk: hunk,
                        headerText: line.content,
                        canMutate: reviewScope == .workingTree && hunk != nil && hunk?.truncated == false,
                        isStaged: showStaged,
                        isMutating: isMutating
                    ))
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

                    let lazySpec = OrbitNativeDiffLazyStyleSpec(
                        renderCache: renderCache,
                        fileCacheKey: cacheKey,
                        cacheLineIndex: idx,
                        fileExtension: fileExt,
                        stylePrefix: "",
                        intralineSpans: intralineByLineIndex[idx] ?? [],
                        findMatches: lineMatches,
                        activeFindMatchId: activeFindMatchId,
                        codeFontSize: codeSize,
                        palette: palette
                    )
                    let anchorId = OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx)
                    out.append(.codeLine(
                        id: anchorId,
                        anchorId: anchorId,
                        lineIndex: idx,
                        line: line,
                        prefix: prefixChar(for: line.kind),
                        attributed: nil,
                        lazyStyle: lazySpec,
                        isSelectedForComment: isSelectedForComment,
                        isActiveFindMatch: isActiveMatchRow,
                        isExpandedContext: false
                    ))

                    for finding in linePatrolFindings {
                        out.append(.hostedCard(
                            id: "patrol::\(finding.id)",
                            view: AnyView(inlinePatrolFindingRow(finding: finding, palette: palette)),
                            estimatedHeight: expandedPatrolFindingIds.contains(finding.id) ? 148 : 54
                        ))
                    }
                    for comment in matchingComments {
                        out.append(.hostedCard(
                            id: "comment::\(comment.id)",
                            view: AnyView(inlineSavedCommentRow(comment: comment, scopeKey: scopeKey, palette: palette)),
                            estimatedHeight: 74
                        ))
                    }
                    if isCommentEditorOpen, let anchor = activeCommentAnchor {
                        out.append(.hostedCard(
                            id: "editor::\(anchor.path)::\(anchor.minLineIndex)::\(anchor.maxLineIndex)",
                            view: AnyView(inlineCommentEditorRow(anchor: anchor, scopeKey: scopeKey, palette: palette)),
                            estimatedHeight: 132
                        ))
                    }
                }
            }
            return out
        }()

        let reloadToken: Int = {
            var h = Hasher()
            h.combine(cacheKey)
            h.combine(OrbitReviewDiffRenderCache.paletteIdentityHash(for: palette))
            h.combine(renderCacheRevision)
            h.combine(builtRows.count)
            h.combine(activeCommentAnchor?.path)
            h.combine(activeCommentAnchor?.minLineIndex)
            h.combine(activeCommentAnchor?.maxLineIndex)
            h.combine(activeFindMatchId)
            h.combine(findQuery)
            h.combine(findCaseSensitive)
            h.combine(findMatchesByFileLine.count)
            h.combine(expandedGapLinesById.values.reduce(0, +))
            h.combine(loadingGapIds.count)
            h.combine(expandedPatrolFindingIds.count)
            h.combine(commentsByLineKey.values.reduce(0) { $0 + $1.count })
            h.combine(isMutating)
            h.combine(showStaged)
            return h.finalize()
        }()

        OrbitMacNativeUnifiedDiffTableView(
            filePath: file.path,
            rows: builtRows,
            reloadToken: reloadToken,
            codeFontSize: codeSize,
            wrapLines: wrapLines,
            maxLineChars: maxChars,
            palette: palette,
            scrollTarget: nativeDiffScrollTarget,
            onRowAction: { action in
                handleRowAction(action, scope: scope, file: file)
            },
            onExpandGap: { gap, gapId, showAll in
                expandContextGap(
                    scope: scope,
                    gap: gap,
                    gapId: gapId,
                    file: file,
                    wsKey: wsKey,
                    review: review,
                    showAll: showAll
                )
            },
            onHunkAction: { hunk, action in
                switch action {
                case .stage:
                    applyHunk(scope: scope, filePath: file.path, hunk: hunk, reverse: false, cached: true)
                case .unstage:
                    applyHunk(scope: scope, filePath: file.path, hunk: hunk, reverse: true, cached: true)
                case .discard:
                    pendingDiscardHunk = (path: file.path, hunk: hunk)
                case .askBtw:
                    let snippet = OrbitReviewAdapters.hunkTextSnippet(filePath: file.path, hunk: hunk)
                    scope.openSideQuestionWithContext(
                        title: "/btw · \(OrbitPathLogic.basename(file.path))",
                        contextSnippet: snippet,
                        store: store
                    )
                }
            },
            onStepHunk: onStepHunk
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "uni::\(cacheKey)") {
            await ensureDiffArtifactsCached(for: file.lines, cacheKey: cacheKey, includeSideBySide: false)
        }
    }

    // MARK: - Unified & Side-by-Side Diff Bodies

    @ViewBuilder
    func unifiedDiffBody(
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
        palette: OrbitPalette,
        embedDirectlyInParentLazyStack: Bool = false
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: cacheKey) ?? [:]
        let gapsByHeaderIndex = renderCache.cachedGaps(forKey: cacheKey)
        let intralineByLineIndex = renderCache.cachedIntralineSpans(forKey: cacheKey) ?? [:]
        let patrolByLineIndex = renderCache.patrolByLineIndex(forFileKey: cacheKey, findings: patrolFindings, file: file)
        let fileExt = (file.path as NSString).pathExtension
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)
        let fullFileLines = renderCache.cachedWorkspaceFileLines(forKey: textKey) ?? []
        let codeSize = diffCodeFontSize

        let rows = ForEach(file.lines.indices, id: \.self) { idx in
                if file.lines.indices.contains(idx) {
                    let line = file.lines[idx]
                    if OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(line) {
                        EmptyView()
                    } else if line.kind == .hunkHeader {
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
                                let stableLineKey = Int(ctxLine.newLine ?? UInt32(rOffset))
                                let syntheticIdx = -(gap.hunkIndex * 100_000 + stableLineKey + 1)
                                let styled = renderCache.styledAttributedLine(
                                    fileCacheKey: "\(cacheKey)::ctx::\(gap.hunkIndex)",
                                    lineIndex: stableLineKey,
                                    line: ctxLine,
                                    fileExtension: fileExt,
                                    prefix: "",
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
                                        handleRowAction(action, scope: scope, file: file)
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
                                .onAppear {
                                    scheduleDiffArtifactsPrewarm(for: file.lines, cacheKey: cacheKey, includeSideBySide: false)
                                }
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
                            prefix: "",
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
                                handleRowAction(action, scope: scope, file: file)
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

        if embedDirectlyInParentLazyStack {
            // Emit diff lines directly into the enclosing `stackedAllFilesDiffView` `LazyVStack`
            // so SwiftUI never nests `LazyVStack` inside `LazyVStack` (prevents height truncation).
            rows
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                rows
            }
            .id(identityKey)
            .padding(.vertical, 6)
            .task(id: "uni::\(cacheKey)") {
                await ensureDiffArtifactsCached(for: file.lines, cacheKey: cacheKey, includeSideBySide: false)
            }
        }
    }

    @ViewBuilder
    func sideBySideDiffBody(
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
        palette: OrbitPalette,
        embedDirectlyInParentLazyStack: Bool = false
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: key) ?? [:]
        let gapsByHeaderIndex = renderCache.cachedGaps(forKey: key)
        let intralineByLineIndex = renderCache.cachedIntralineSpans(forKey: key) ?? [:]
        let cachedRows = renderCache.cachedSideBySideRows(forKey: key)
        let patrolByLineIndex = renderCache.patrolByLineIndex(forFileKey: key, findings: patrolFindings, file: file)
        let fileExt = (file.path as NSString).pathExtension
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)
        let fullFileLines = renderCache.cachedWorkspaceFileLines(forKey: textKey) ?? []
        let codeSize = diffCodeFontSize
        let totalRowWidth = columnWidth * 2 + 1

        if cachedRows == nil && !file.lines.isEmpty {
            let spinner = HStack(spacing: 8) {
                OrbitMacActivitySpinner(.compact)
                Text(OrbitL10n.tr("Formatting side-by-side diff…"))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(16)
            .frame(width: totalRowWidth, alignment: .leading)

            if embedDirectlyInParentLazyStack {
                spinner.onAppear {
                    scheduleDiffArtifactsPrewarm(for: file.lines, cacheKey: key, includeSideBySide: true)
                }
            } else {
                spinner.task(id: "sbs::\(key)") {
                    await ensureDiffArtifactsCached(for: file.lines, cacheKey: key, includeSideBySide: true)
                }
            }
        } else {
            let rows = ForEach(cachedRows ?? []) { row in
                        if row.isHunkHeader,
                           let header = row.headerText,
                           OrbitDiffMetaFilter.shouldHidePlumbingHeaderText(header)
                        {
                            EmptyView()
                        } else if row.isHunkHeader {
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
                                    let stableLineKey = Int(ctxLine.newLine ?? UInt32(rOffset))
                                    let ctxRow = OrbitSideBySideDiffRow(
                                        id: -(gap.hunkIndex * 100_000 + stableLineKey + 1),
                                        leftLine: ctxLine,
                                        rightLine: ctxLine,
                                        sourceLineIndex: -(gap.hunkIndex * 100_000 + stableLineKey + 1),
                                        leftSourceIndex: nil,
                                        rightSourceIndex: nil
                                    )
                                    let styled = renderCache.styledAttributedLine(
                                        fileCacheKey: "\(key)::sbs-ctx::\(gap.hunkIndex)",
                                        lineIndex: stableLineKey,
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
                                            handleRowAction(action, scope: scope, file: file)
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
                                    .onAppear {
                                        scheduleDiffArtifactsPrewarm(for: file.lines, cacheKey: key, includeSideBySide: true)
                                    }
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
                                    handleRowAction(action, scope: scope, file: file)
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

            if embedDirectlyInParentLazyStack {
                rows
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    rows
                }
                .id(identityKey)
                .padding(.vertical, 6)
                .task(id: "sbs::\(key)") {
                    await ensureDiffArtifactsCached(for: file.lines, cacheKey: key, includeSideBySide: true)
                }
            }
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

    private func handleRowAction(
        _ action: OrbitDiffRowAction,
        scope: OrbitInspectorTabScopeContext,
        file: FfiDiffFile
    ) {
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
            scope.openSideQuestionWithContext(
                title: "/btw · \(OrbitPathLogic.basename(filePath))",
                contextSnippet: "\(loc)\n\(prefix)\(content)",
                store: store
            )
        }
    }
}
