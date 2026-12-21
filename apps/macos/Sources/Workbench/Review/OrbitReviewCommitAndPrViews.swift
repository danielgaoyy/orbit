import AppKit
import Foundation
import SwiftUI

// MARK: - Compact Inline Commit Drawer (Gated `stagedCount == 0`, Scoped to `(hostId, cwd)`)

struct OrbitMacReviewCommitFooter: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let hostId: String
    let cwd: String
    let wsKey: String
    @Binding var isMutating: Bool
    @Binding var isExpanded: Bool
    @Binding var commitMessageDraft: String
    @Binding var amendLastCommit: Bool
    let showStaged: Bool
    let stagedCount: Int
    let unstagedCount: Int
    let aheadCount: Int
    let onStageAll: () -> Void
    let onUnstageAll: () -> Void

    private enum CommitField: Hashable {
        case summary
        case body
    }

    @State private var commitSummary: String = ""
    @State private var commitBody: String = ""
    @State private var showBodyEditor: Bool = false
    @State private var pushAfterCommit: Bool = false
    @State private var isGeneratingMessage: Bool = false
    @State private var historyCursor: Int? = nil
    @FocusState private var focusedField: CommitField?

    private var requiresStageAllBeforeCommit: Bool {
        !amendLastCommit && stagedCount == 0 && unstagedCount > 0
    }

    private var hasNothingToCommit: Bool {
        !amendLastCommit && stagedCount == 0 && unstagedCount == 0
    }

    private var primaryCommitButtonLabel: String {
        if amendLastCommit {
            return pushAfterCommit ? OrbitL10n.tr("Amend & Push") : OrbitL10n.tr("Amend")
        }
        if requiresStageAllBeforeCommit {
            return pushAfterCommit
                ? OrbitL10n.tr("Stage All, Commit & Push")
                : OrbitL10n.tr("Stage All & Commit")
        }
        return pushAfterCommit ? OrbitL10n.tr("Commit & Push") : OrbitL10n.tr("Commit")
    }

    var body: some View {
        let history = store.workbench.commitHistoryByWorkspaceKey[wsKey] ?? []

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(
                    stagedCount > 0
                        ? OrbitL10n.fmt("%d staged", stagedCount)
                        : (unstagedCount > 0
                            ? OrbitL10n.fmt("0 staged · %d unstaged", unstagedCount)
                            : OrbitL10n.tr("Nothing staged"))
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(stagedCount > 0 ? palette.fgSecondary : palette.fgMuted)

                Spacer()

                if !history.isEmpty {
                    HStack(spacing: 2) {
                        Button {
                            recallHistory(step: -1, history: history)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.fgMuted)
                        .help(OrbitL10n.tr("Previous Commit Message (↑)"))

                        Button {
                            recallHistory(step: 1, history: history)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.fgMuted)
                        .help(OrbitL10n.tr("Next Commit Message (↓)"))
                    }
                }

                if stagedCount > 0 {
                    Button(OrbitL10n.tr("Unstage All"), action: onUnstageAll)
                        .controlSize(.mini)
                        .disabled(isMutating)
                }
                if unstagedCount > 0 {
                    Button(OrbitL10n.tr("Stage All"), action: onStageAll)
                        .controlSize(.mini)
                        .disabled(isMutating)
                }

                if aheadCount > 0 {
                    Button {
                        isMutating = true
                        Task { @MainActor in
                            defer { isMutating = false }
                            _ = await OrbitScopedGitCoordinator.pushBranch(
                                store: store,
                                hostId: hostId,
                                cwd: cwd,
                                setUpstream: true
                            )
                        }
                    } label: {
                        Text("\(OrbitL10n.tr("Push")) ↑\(aheadCount)")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .controlSize(.mini)
                    .disabled(isMutating)
                }

                Button {
                    isExpanded = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                TextField(OrbitL10n.tr("Commit summary…"), text: $commitSummary)
                    .font(.system(size: 13))
                    .focused($focusedField, equals: .summary)
                    .orbitQuietFieldChrome(
                        palette: palette,
                        height: 28,
                        cornerRadius: 6,
                        isFocused: focusedField == .summary
                    )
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
                        .foregroundStyle(showBodyEditor ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 26, height: 26)
                        .background(
                            showBodyEditor ? palette.activeRowFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Toggle Commit Description Body"))

                Button {
                    guard !isGeneratingMessage else { return }
                    isGeneratingMessage = true
                    Task { @MainActor in
                        defer { isGeneratingMessage = false }
                        if let generated = await OrbitScopedGitCoordinator.generateCommitMessage(
                            store: store,
                            hostId: hostId,
                            cwd: cwd
                        ) {
                            applyCommitText(generated)
                        }
                    }
                } label: {
                    if isGeneratingMessage {
                        OrbitMacActivitySpinner(.inline)
                            .frame(width: 26, height: 26)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 26, height: 26)
                    }
                }
                .buttonStyle(.plain)
                .disabled(isMutating || isGeneratingMessage)
                .help(OrbitL10n.tr("Generate Commit Message"))
            }

            if showBodyEditor {
                TextEditor(text: $commitBody)
                    .font(.system(size: 11, design: .monospaced))
                    .focused($focusedField, equals: .body)
                    .frame(height: 52)
                    .padding(4)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
            }

            HStack(spacing: 10) {
                Toggle(OrbitL10n.tr("Amend"), isOn: $amendLastCommit)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))

                Toggle(OrbitL10n.tr("Push"), isOn: $pushAfterCommit)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))

                Spacer()

                Button(primaryCommitButtonLabel) {
                    commitNow()
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .keyboardShortcut(focusedField != nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .disabled(
                    isMutating
                        || hasNothingToCommit
                        || commitSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                .help(
                    hasNothingToCommit
                        ? OrbitL10n.tr("No changes available to commit")
                        : OrbitL10n.tr("Commit changes (⌘↵)")
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.drawer)
        .onAppear {
            syncLocalFields(from: commitMessageDraft)
        }
        .onChange(of: commitMessageDraft) { _, next in
            if combinedDraft() != next {
                syncLocalFields(from: next)
            }
        }
        .onChange(of: commitSummary) { _, _ in
            let combined = combinedDraft()
            if commitMessageDraft != combined {
                commitMessageDraft = combined
            }
        }
        .onChange(of: commitBody) { _, _ in
            let combined = combinedDraft()
            if commitMessageDraft != combined {
                commitMessageDraft = combined
            }
        }
    }

    private func combinedDraft() -> String {
        let head = commitSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = commitBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { return commitSummary }
        return "\(head)\n\n\(body)"
    }

    private func syncLocalFields(from full: String) {
        let normalized = full.replacingOccurrences(of: "\r\n", with: "\n")
        if let nlIdx = normalized.firstIndex(of: "\n") {
            commitSummary = String(normalized[..<nlIdx])
            let rest = String(normalized[normalized.index(after: nlIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            commitBody = rest
            if !rest.isEmpty { showBodyEditor = true }
        } else {
            commitSummary = normalized
            commitBody = ""
        }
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
        commitMessageDraft = combinedDraft()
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
                commitMessageDraft = ""
            }
        }
    }

    private func commitNow() {
        guard !hasNothingToCommit else { return }
        let head = commitSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !head.isEmpty else { return }
        let body = commitBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullMessage = body.isEmpty ? head : "\(head)\n\n\(body)"
        let stageFirst = requiresStageAllBeforeCommit
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            if await OrbitScopedGitCoordinator.commitChanges(
                store: store,
                hostId: hostId,
                cwd: cwd,
                wsKey: wsKey,
                message: fullMessage,
                stageAllFirst: stageFirst,
                amend: amendLastCommit,
                pushAfter: pushAfterCommit
            ) {
                commitSummary = ""
                commitBody = ""
                commitMessageDraft = ""
                historyCursor = nil
                amendLastCommit = false
                isExpanded = false
            }
        }
    }
}

// MARK: - Scoped PR Status Bar (`P2-INSP-01` & `P2-INSP-02`)

struct OrbitMacGitPrStatusBarView: View {
    @Bindable var store: OrbitMacAppStore
    let prStatus: GitPrStatus
    var scope: OrbitInspectorTabScopeContext? = nil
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
                       let url = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(rawUrl)
                    {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let number = prStatus.number {
                            Text("#\(number)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        Text(prStatus.title ?? OrbitL10n.tr("Pull Request"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)

                if prStatus.isDraft {
                    Text(OrbitL10n.tr("Draft"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                }

                Spacer(minLength: 4)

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
                                .font(.system(size: 11))
                            Text("\(prStatus.passingChecks)/\(prStatus.checks.count)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(ciColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ciColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if !unresolvedComments.isEmpty {
                    Button {
                        showCommentsDrawer.toggle()
                        if showCommentsDrawer { showChecksDrawer = false }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 11))
                            Text("\(unresolvedComments.count)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if showChecksDrawer {
                VStack(alignment: .leading, spacing: 4) {
                    if prStatus.failingChecks > 0 {
                        HStack {
                            Text(OrbitL10n.fmt("%d failing check(s)", prStatus.failingChecks))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.danger)
                            Spacer()
                            Button(OrbitL10n.tr("Fix Failing CI")) {
                                let prompt = OrbitGitCollabLogic.formatFixFailingCiPrompt(summary)
                                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                            }
                            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                        }
                    }

                    ForEach(prStatus.checks, id: \.name) { check in
                        HStack(spacing: 6) {
                            Image(systemName: checkIcon(check.state))
                                .font(.system(size: 11))
                                .foregroundStyle(checkColor(check.state, palette: palette))
                            Text(check.name)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Spacer()
                            if let details = check.detailsUrl,
                               let url = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(details)
                            {
                                Button(OrbitL10n.tr("Logs")) {
                                    NSWorkspace.shared.open(url)
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                .padding(8)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            if showCommentsDrawer {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.fmt("%d unresolved review comment(s)", unresolvedComments.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Button(OrbitL10n.tr("Fix Review Comments")) {
                            let prompt = OrbitGitCollabLogic.formatFixReviewCommentsPrompt(summary)
                            store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        }
                        .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    }

                    ForEach(Array(unresolvedComments.prefix(8).enumerated()), id: \.offset) { _, comment in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text("@\(comment.author)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                if let path = comment.path, !path.isEmpty {
                                    Button {
                                        if let scope {
                                            scope.openFileAtLocation(
                                                path: path,
                                                line: comment.startLine ?? comment.line,
                                                endLine: comment.line,
                                                store: store
                                            )
                                        } else {
                                            store.openFileAtLocation(
                                                path: path,
                                                line: comment.startLine ?? comment.line,
                                                endLine: comment.line
                                            )
                                        }
                                    } label: {
                                        Text(OrbitGitCollabLogic.formatPathLineRange(path: path, startLine: comment.startLine ?? comment.line, endLine: comment.line))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .underline()
                                    }
                                    .buttonStyle(.plain)
                                }
                                Spacer()
                            }
                            Text(comment.body)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(3)
                        }
                        .padding(6)
                        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .padding(8)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(palette.drawer)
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

// MARK: - Scoped Create Pull Request Sheet (*Orbital Quiet Precision* Chrome)

struct OrbitMacCreatePrSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let cwd: String
    let currentBranch: String?
    let onCreated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @State private var baseBranch: String = ""
    @State private var isDraft: Bool = false
    @State private var isSubmitting: Bool = false

    private var wsKey: String {
        OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let branches = store.workbench.gitBranchesByWorkspaceKey[wsKey] ?? []

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "arrow.triangle.pull")
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr("Create Pull Request"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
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
                    .font(.system(size: 13))
                    .orbitQuietFieldChrome(palette: palette, height: 28, cornerRadius: 6)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Base Branch (optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                HStack(spacing: 6) {
                    TextField("main", text: $baseBranch)
                        .font(.system(size: 13, design: .monospaced))
                        .orbitQuietFieldChrome(palette: palette, height: 28, cornerRadius: 6)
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
                    .font(.system(size: 13))
                    .frame(minHeight: 130)
                    .padding(4)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
            }

            Toggle(OrbitL10n.tr("Create as Draft PR"), isOn: $isDraft)
                .toggleStyle(.checkbox)
                .font(.system(size: 13))

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(OrbitL10n.tr("Create PR")) {
                    submit()
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(isSubmitting || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480)
        .background(palette.drawer)
        .orbitSheetBackdropDismissDisabled(isSubmitting)
        .onAppear {
            if title.isEmpty {
                title = OrbitGitCollabLogic.deriveDefaultPrTitle(branch: currentBranch)
            }
            Task { @MainActor in
                _ = await OrbitScopedGitCoordinator.fetchBranches(store: store, hostId: hostId, cwd: cwd)
            }
        }
    }

    private func submit() {
        guard !hostId.isEmpty, !cwd.isEmpty else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanBase = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        isSubmitting = true
        Task { @MainActor in
            defer { isSubmitting = false }
            let ok = await store.createPullRequest(
                title: cleanTitle,
                body: bodyText,
                baseBranch: cleanBase.isEmpty ? nil : cleanBase,
                draft: isDraft,
                hostId: hostId,
                cwd: cwd
            )
            if ok {
                onCreated()
                dismiss()
            }
        }
    }
}
