import AppKit
import Foundation
import SwiftUI

// MARK: - Hunk Headers, Inline Patrol Cards, Multi-Line Review Comments & Scoped Git Mutations

extension OrbitMacReviewWorkbenchView {

    @ViewBuilder
    func hunkHeaderRow(
        scope: OrbitInspectorTabScopeContext,
        filePath: String,
        hunk: OrbitDiffHunk,
        headerText: String,
        palette: OrbitPalette
    ) -> some View {
        let parts = OrbitDiffHunkHeaderFormatter.splitHeader(headerText)

        VStack(spacing: 0) {
            OrbitMacHairline()
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text(parts.range)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize()
                    if let ctx = parts.context {
                        Text(ctx)
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if reviewScope == .workingTree && !hunk.truncated {
                    ViewThatFits(in: .horizontal) {
                        hunkMutationButtons(
                            scope: scope,
                            filePath: filePath,
                            hunk: hunk,
                            compact: false,
                            palette: palette
                        )
                        hunkMutationButtons(
                            scope: scope,
                            filePath: filePath,
                            hunk: hunk,
                            compact: true,
                            palette: palette
                        )
                    }
                    .fixedSize()
                }

                Button {
                    let snippet = OrbitReviewAdapters.hunkTextSnippet(filePath: filePath, hunk: hunk)
                    scope.openSideQuestionWithContext(
                        title: "/btw · \(OrbitPathLogic.basename(filePath))",
                        contextSnippet: snippet,
                        store: store
                    )
                } label: {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(OrbitL10n.tr("Ask /btw about this hunk"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.subtleFill.opacity(palette.isDark ? 0.55 : 0.65))
            OrbitMacHairline()
        }
    }

    @ViewBuilder
    private func hunkMutationButtons(
        scope: OrbitInspectorTabScopeContext,
        filePath: String,
        hunk: OrbitDiffHunk,
        compact: Bool,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 4) {
            if showStaged {
                Button {
                    applyHunk(scope: scope, filePath: filePath, hunk: hunk, reverse: true, cached: true)
                } label: {
                    Text(compact ? OrbitL10n.tr("Unstage") : OrbitL10n.tr("Unstage Hunk"))
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isMutating)
            } else {
                Button {
                    applyHunk(scope: scope, filePath: filePath, hunk: hunk, reverse: false, cached: true)
                } label: {
                    Text(compact ? OrbitL10n.tr("Stage") : OrbitL10n.tr("Stage Hunk"))
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isMutating)

                if compact {
                    Button {
                        pendingDiscardHunk = (path: filePath, hunk: hunk)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.plain)
                    .disabled(isMutating)
                    .help(OrbitL10n.tr("Discard Hunk"))
                } else {
                    Button {
                        pendingDiscardHunk = (path: filePath, hunk: hunk)
                    } label: {
                        Text(OrbitL10n.tr("Discard"))
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(palette.danger)
                    .disabled(isMutating)
                }
            }
        }
    }

    @ViewBuilder
    func inlinePatrolFindingRow(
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
    func inlineCommentEditorRow(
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
                .font(.system(size: 13))
                .orbitQuietFieldChrome(palette: palette, height: 28, cornerRadius: 6)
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
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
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
    func inlineSavedCommentRow(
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
    func inlineCommentsBatchBar(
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
            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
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

    func askBtwAboutFile(scope: OrbitInspectorTabScopeContext, file: FfiDiffFile) {
        let snippet = file.lines.prefix(60).map { prefixChar(for: $0.kind) + $0.content }.joined(separator: "\n")
        scope.openSideQuestionWithContext(
            title: "/btw · \(OrbitPathLogic.basename(file.path))",
            contextSnippet: "Diff for \(file.path):\n\(snippet)",
            store: store
        )
    }

    // MARK: - Scoped Mutation Actions

    func stagePaths(scope: OrbitInspectorTabScopeContext, paths: [String]) {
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

    func unstagePaths(scope: OrbitInspectorTabScopeContext, paths: [String]) {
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

    func stageAll(scope: OrbitInspectorTabScopeContext) {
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

    func unstageAll(scope: OrbitInspectorTabScopeContext) {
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

    func discardFile(scope: OrbitInspectorTabScopeContext, path: String, includeUntracked: Bool) {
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

    func applyHunk(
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

    func prefixChar(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        case .hunkHeader, .meta: return ""
        }
    }
}
