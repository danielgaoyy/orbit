import AppKit
import Foundation
import SwiftUI

// MARK: - Compact Changed-File Picker Popover (<= 280pt, Tauri Parity)

struct OrbitReviewFilePickerPopover: View {
    let rawFiles: [FfiDiffFile]
    @Binding var filterQuery: String
    @Binding var showAllFiles: Bool
    @Binding var selectedFilePath: String?
    let viewedPaths: Set<String>
    let untrackedPaths: Set<String>
    let palette: OrbitPalette
    let onSelectFile: (FfiDiffFile) -> Void
    let onSelectAll: () -> Void

    private var filtered: [FfiDiffFile] {
        let q = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rawFiles }
        return rawFiles.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter changed files…"),
                text: $filterQuery,
                palette: palette
            )

            Button {
                onSelectAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showAllFiles ? "checkmark" : "square.stack.3d.up")
                        .font(.system(size: 11, weight: showAllFiles ? .semibold : .regular))
                        .foregroundStyle(showAllFiles ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 14)

                    Text(OrbitL10n.fmt("All Files (%d)", filtered.count))
                        .font(.system(size: 13, weight: showAllFiles ? .semibold : .regular))
                        .foregroundStyle(palette.fgPrimary)

                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    showAllFiles ? palette.activeRowFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
            }
            .buttonStyle(.plain)

            OrbitMacHairline()

            if filtered.isEmpty {
                Text(OrbitL10n.tr("No matching changed files"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered, id: \.path) { file in
                            let isSelected = !showAllFiles && selectedFilePath == file.path
                            let isViewed = viewedPaths.contains(file.path)
                            let isUntracked = untrackedPaths.contains(file.path)

                            Button {
                                onSelectFile(file)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(
                                        systemName: isViewed
                                            ? "checkmark.circle.fill"
                                            : OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path))
                                    )
                                    .font(.system(size: 11))
                                    .foregroundStyle(isViewed ? palette.direct : palette.fgMuted)
                                    .frame(width: 14)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(OrbitPathLogic.basename(file.path))
                                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        let dir = (file.path as NSString).deletingLastPathComponent
                                        if !dir.isEmpty && dir != "." {
                                            Text(dir)
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgFaint)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    if isUntracked {
                                        Text("U")
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(palette.warning)
                                    }

                                    Text("+\(file.additions)")
                                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(palette.added)

                                    Text("-\(file.deletions)")
                                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(palette.removed)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected ? palette.activeRowFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }
}

// MARK: - Native Git Branch Switcher Popover (<= 280pt, Scoped)

struct OrbitMacGitBranchSwitcherPopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let cwd: String
    let currentBranch: String?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var newBranchName: String = ""
    @State private var showCreateForm: Bool = false
    @State private var isLoading: Bool = false
    @State private var isSwitching: Bool = false
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isCreateFocused: Bool

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let allBranches = store.workbench.activeGitBranches
        let ordered = OrbitBranchPickerLogic.filterAndOrderBranches(allBranches, query: query)
        let eligibility = OrbitBranchPickerLogic.canOfferCreateBranch(query: query, branches: allBranches)

        let localNames = Set(allBranches.map(\.name))
        let remoteTrackingRefs: [String] = {
            var seen: Set<String> = []
            var refs: [String] = []
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for branch in allBranches {
                if let upstream = branch.upstream?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !upstream.isEmpty,
                   seen.insert(upstream).inserted
                {
                    if needle.isEmpty || upstream.lowercased().contains(needle) {
                        refs.append(upstream)
                    }
                }
            }
            return refs
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Switch Branch"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if isLoading || isSwitching {
                    ProgressView().controlSize(.mini)
                }
            }

            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Search or new branch…"),
                text: $query,
                palette: palette,
                onSubmit: {
                    if let first = ordered.first(where: { !$0.isCurrent && $0.worktreePath == nil }) {
                        switchToBranch(first.name, create: false)
                    } else if eligibility.canCreate {
                        switchToBranch(eligibility.normalizedName, create: true)
                    }
                }
            )
            .focused($isSearchFocused)

            if eligibility.canCreate {
                Button {
                    switchToBranch(eligibility.normalizedName, create: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.fmt("Create \"%@\"", eligibility.normalizedName))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(palette.activeRowFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isSwitching)
            } else if let reason = eligibility.invalidReason {
                Text(
                    reason == .whitespace
                        ? OrbitL10n.tr("Branch names cannot contain spaces.")
                        : OrbitL10n.tr("Invalid Git branch name.")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.warning)
            }

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if ordered.isEmpty && remoteTrackingRefs.isEmpty {
                        Text(isLoading ? OrbitL10n.tr("Loading branches…") : OrbitL10n.tr("No matching branches"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        if !ordered.isEmpty {
                            Text(OrbitL10n.tr("Local"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 4)
                                .padding(.top, 2)

                            ForEach(ordered, id: \.name) { branch in
                                let isCurrent = branch.isCurrent || branch.name == currentBranch
                                let blockedByWorktree = !isCurrent && (branch.worktreePath?.isEmpty == false)

                                Button {
                                    guard !isCurrent && !blockedByWorktree else { return }
                                    switchToBranch(branch.name, create: false)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isCurrent ? "checkmark" : "arrow.triangle.branch")
                                            .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? palette.direct : palette.fgMuted)
                                            .frame(width: 14)

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(branch.name)
                                                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular, design: .monospaced))
                                                .foregroundStyle(blockedByWorktree ? palette.fgMuted : palette.fgPrimary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)

                                            if let wt = branch.worktreePath, !wt.isEmpty {
                                                Text("\(OrbitL10n.tr("Worktree:")) \(OrbitBranchPickerLogic.formatWorktreeShortPath(wt))")
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.warning)
                                                    .lineLimit(1)
                                            } else if let upstream = branch.upstream, !upstream.isEmpty {
                                                Text(upstream)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.fgFaint)
                                                    .lineLimit(1)
                                            }
                                        }

                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .background(
                                        isCurrent ? palette.activeRowFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isSwitching || blockedByWorktree)
                            }
                        }

                        if !remoteTrackingRefs.isEmpty {
                            Text(OrbitL10n.tr("Remote"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 4)
                                .padding(.top, 6)

                            ForEach(remoteTrackingRefs, id: \.self) { remoteRef in
                                let leafName = remoteRef.split(separator: "/", maxSplits: 1).last.map(String.init) ?? remoteRef
                                let hasLocal = localNames.contains(leafName)

                                Button {
                                    if hasLocal {
                                        switchToBranch(leafName, create: false)
                                    } else {
                                        switchToBranch(leafName, create: true, startPoint: remoteRef)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "cloud")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                            .frame(width: 14)

                                        Text(remoteRef)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                }
                                .buttonStyle(.plain)
                                .disabled(isSwitching)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 220)

            OrbitMacHairline()

            if showCreateForm {
                let validation = OrbitBranchPickerLogic.canOfferCreateBranch(query: newBranchName, branches: allBranches)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("feat/new-branch"), text: $newBranchName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 7)
                            .frame(height: 26)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .focused($isCreateFocused)
                            .onAppear {
                                isCreateFocused = true
                            }
                            .onSubmit {
                                guard validation.canCreate else { return }
                                switchToBranch(validation.normalizedName, create: true)
                            }

                        Button(OrbitL10n.tr("Create")) {
                            guard validation.canCreate else { return }
                            switchToBranch(validation.normalizedName, create: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isSwitching || !validation.canCreate)
                    }

                    if validation.exactMatchExists {
                        Text(OrbitL10n.tr("A branch with this name already exists."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.warning)
                    } else if let reason = validation.invalidReason {
                        Text(
                            reason == .whitespace
                                ? OrbitL10n.tr("Branch names cannot contain spaces.")
                                : OrbitL10n.tr("Invalid Git branch name.")
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(palette.warning)
                    }
                }
            } else {
                Button {
                    showCreateForm = true
                    if !query.isEmpty && newBranchName.isEmpty {
                        newBranchName = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    isCreateFocused = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text(OrbitL10n.tr("Create New Branch…"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                    }
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
        .onAppear {
            isSearchFocused = true
            refreshBranches()
        }
    }

    private func refreshBranches() {
        isLoading = true
        Task { @MainActor in
            defer { isLoading = false }
            _ = await OrbitScopedGitCoordinator.fetchBranches(store: store, hostId: hostId, cwd: cwd)
        }
    }

    private func switchToBranch(_ branch: String, create: Bool, startPoint: String? = nil) {
        isSwitching = true
        Task { @MainActor in
            defer { isSwitching = false }
            if await OrbitScopedGitCoordinator.checkoutBranch(
                store: store,
                hostId: hostId,
                cwd: cwd,
                branch: branch,
                create: create,
                startPoint: startPoint
            ) {
                onDismiss()
            }
        }
    }
}

// MARK: - Compact Inline Commit Drawer (Gated `stagedCount == 0`)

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
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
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
                        ProgressView().controlSize(.mini)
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
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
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
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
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

// MARK: - Stash Popover + Collapsible Rebase Onto Picker (<= 280pt, Scoped)

struct OrbitMacGitStashAndRebasePopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let cwd: String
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

        VStack(alignment: .leading, spacing: 8) {
            Text(OrbitL10n.tr("Git Stashes"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField(OrbitL10n.tr("Optional message…"), text: $stashMessage)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 7)
                        .frame(height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Button(OrbitL10n.tr("Stash")) {
                        pushStash()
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

            if store.activeGitStashes.isEmpty {
                Text(OrbitL10n.tr("No stashes saved"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.activeGitStashes, id: \.stashRef) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Text(entry.stashRef)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                    if let branch = entry.branch, !branch.isEmpty {
                                        Text(branch)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                Text(entry.message)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(2)

                                HStack(spacing: 6) {
                                    Button(OrbitL10n.tr("Apply")) {
                                        popOrApplyStash(entry: entry, drop: false)
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Button(OrbitL10n.tr("Pop")) {
                                        popOrApplyStash(entry: entry, drop: true)
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Spacer()

                                    if pendingDropRef == entry.stashRef {
                                        Button(OrbitL10n.tr("Confirm"), role: .destructive) {
                                            pendingDropRef = nil
                                            dropStash(entry: entry)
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
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 180)
            }

            OrbitMacHairline()

            DisclosureGroup(OrbitL10n.tr("Rebase Onto…"), isExpanded: $showRebaseSection) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("origin/main"), text: $rebaseTargetRef)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 7)
                            .frame(height: 26)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        Button(OrbitL10n.tr("Rebase")) {
                            startRebase()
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
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(palette.fgSecondary)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
        .onAppear {
            Task { @MainActor in
                _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
                _ = await OrbitScopedGitCoordinator.fetchBranches(store: store, hostId: hostId, cwd: cwd)
            }
        }
    }

    private func pushStash() {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return }
        let cleanMsg = stashMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let untracked = includeUntracked
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitStashSave(
                        hostId: hostId,
                        cwd: cwd,
                        message: cleanMsg.isEmpty ? nil : cleanMsg,
                        includeUntracked: untracked
                    )
                }
                stashMessage = ""
                store.showToast(OrbitL10n.tr("Saved changes to stash"), style: .success)
                _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
                OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func popOrApplyStash(entry: GitStashEntry, drop: Bool) {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    if drop {
                        try core.gitStashPop(hostId: hostId, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
                    } else {
                        try core.gitStashApply(hostId: hostId, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
                    }
                }
                store.showToast(
                    drop ? "\(OrbitL10n.tr("Popped")) \(entry.stashRef)" : "\(OrbitL10n.tr("Applied")) \(entry.stashRef)",
                    style: .success
                )
                _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
                OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func dropStash(entry: GitStashEntry) {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitStashDrop(hostId: hostId, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
                }
                store.showToast("\(OrbitL10n.tr("Dropped")) \(entry.stashRef)", style: .success)
                _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func startRebase() {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return }
        let target = rebaseTargetRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            do {
                let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitRebaseStart(hostId: hostId, cwd: cwd, ontoRef: target)
                }
                store.workbench.activeGitRebaseStatus = outcome.status
                store.showToast(
                    outcome.summary.isEmpty ? OrbitL10n.fmt("Rebased onto %@", target) : outcome.summary,
                    style: outcome.status.conflictedFiles.isEmpty ? .success : .warning
                )
                _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
                OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
                onDismiss()
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }
}

// MARK: - PR Status Bar

struct OrbitMacGitPrStatusBarView: View {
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
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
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
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }

                    ForEach(Array(unresolvedComments.prefix(8).enumerated()), id: \.offset) { _, comment in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text("@\(comment.author)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                if let path = comment.path, !path.isEmpty {
                                    Button {
                                        store.openFileAtLocation(path: path, line: comment.startLine ?? comment.line, endLine: comment.line)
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

// MARK: - Create Pull Request Sheet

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

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let branches = store.workbench.activeGitBranches

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "arrow.triangle.pull")
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr("Create Pull Request"))
                    .font(.system(size: 15, weight: .semibold))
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
                    .font(.system(size: 13))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Base Branch (optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                HStack(spacing: 6) {
                    TextField("main", text: $baseBranch)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13, design: .monospaced))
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
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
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
                _ = await OrbitScopedGitCoordinator.fetchBranches(store: store, hostId: hostId, cwd: cwd)
            }
        }
    }

    private func submit() {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanBase = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        isSubmitting = true
        Task { @MainActor in
            defer { isSubmitting = false }
            do {
                let created = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitCreatePr(
                        hostId: hostId,
                        cwd: cwd,
                        title: cleanTitle,
                        body: bodyText,
                        base: cleanBase.isEmpty ? nil : cleanBase,
                        draft: isDraft
                    )
                }
                let label = created.number.map { "PR #\($0)" } ?? OrbitL10n.tr("Pull Request")
                store.showToast(
                    OrbitL10n.fmt("Created %@", label),
                    style: .success,
                    actionLabel: OrbitL10n.tr("Open PR"),
                    actionKind: .openExternalURL(created.url),
                    durationSeconds: 6.0
                )
                onCreated()
                dismiss()
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }
}

// MARK: - 3-Way Git Conflict Resolver Sheet

struct OrbitMacGitConflictResolverSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let cwd: String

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
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(OrbitL10n.fmt("%d conflicted file(s)", conflicts.count))
                    .font(.system(size: 11))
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
                                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            Text(file.isBinary ? OrbitL10n.tr("Binary") : OrbitL10n.fmt("%d block(s)", file.totalBlocks))
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgMuted)
                                        }
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(isSelected ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                    }
                    .frame(width: 210)
                    .background(palette.drawer)

                    OrbitMacHairline(axis: .vertical)

                    if let file = activeFile {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                Text(file.path)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                                        conflicts: [file],
                                        rebaseStatus: rebase
                                    )
                                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                                    store.showToast(OrbitL10n.tr("Sent file conflict to Composer"), style: .info)
                                    dismiss()
                                } label: {
                                    Label(OrbitL10n.tr("Ask Agent"), systemImage: "sparkles")
                                }
                                .controlSize(.small)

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
                                            .font(.system(size: 13))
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
                if !conflicts.isEmpty {
                    Button {
                        let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                            conflicts: conflicts,
                            rebaseStatus: rebase
                        )
                        store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        store.showToast(OrbitL10n.tr("Sent conflict context to Composer"), style: .info)
                        dismiss()
                    } label: {
                        Label(OrbitL10n.tr("Ask Agent to Resolve Conflicts"), systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if rebase?.inProgress == true {
                    Button(OrbitL10n.tr("Abort Rebase"), role: .destructive) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: true)
                            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
                            dismiss()
                        }
                    }
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Continue Rebase")) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: false)
                            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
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
        .frame(width: 840, height: 560)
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
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 110)
                        .padding(4)
                        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderStrong, lineWidth: 1)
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
                VStack(alignment: .leading, spacing: 2) {
                    Text("OURS (\(block.oursLabel))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.added)
                    Text(block.ours.isEmpty ? "(empty)" : block.ours)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.added.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                if let base = block.base {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("BASE (\(block.baseLabel ?? "ancestor"))")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                        Text(base.isEmpty ? "(empty)" : base)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("THEIRS (\(block.theirsLabel))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                    Text(block.theirs.isEmpty ? "(empty)" : block.theirs)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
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
            _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
        }
    }
}

// MARK: - Orbit Patrol Report Panel

struct OrbitMacPatrolReportPanelView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String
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
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr("Orbit Patrol"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)

                if let report {
                    verdictBadge(OrbitPatrolReportModel.computeVerdict(report))
                }

                Spacer()

                Button {
                    Task { @MainActor in
                        _ = await store.runPrPatrolAndStoreReport(hostId: hostId, cwd: cwd)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11))
                        }
                        Text(report == nil ? OrbitL10n.tr("Run") : OrbitL10n.tr("Re-run"))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .controlSize(.small)
                .disabled(isRunning)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }

            if isRunning && report == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Analyzing diff for security, correctness, and concurrency risks…"))
                        .font(.system(size: 11))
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

                HStack(spacing: 6) {
                    severityFilterPill(label: "\(OrbitL10n.tr("All")) (\(counts.total))", severity: nil)
                    severityFilterPill(label: "P0 (\(counts.p0))", severity: .p0)
                    severityFilterPill(label: "P1 (\(counts.p1))", severity: .p1)
                    severityFilterPill(label: "P2 (\(counts.p2))", severity: .p2)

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

                if !report.findings.isEmpty || !filterQuery.isEmpty {
                    OrbitInspectorFilterBar(
                        placeholder: OrbitL10n.tr("Filter findings…"),
                        text: $filterQuery,
                        palette: palette
                    )
                }

                if visibleFindings.isEmpty {
                    Text(
                        report.findings.isEmpty
                            ? OrbitL10n.tr("No issues detected — changes look clean.")
                            : OrbitL10n.tr("No findings match the current filter.")
                    )
                    .font(.system(size: 11))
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
                    .frame(maxHeight: 210)
                }
            } else {
                Text(OrbitL10n.tr("Run Orbit Patrol to inspect your branch changes for bugs, security risks, and regressions."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(10)
        .background(palette.drawer)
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
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    @ViewBuilder
    private func severityFilterPill(label: String, severity: OrbitPatrolSeverity?) -> some View {
        let isSelected = selectedSeverity == severity
        Button(label) {
            selectedSeverity = severity
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(isSelected ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: Capsule())
    }

    @ViewBuilder
    private func findingCard(_ finding: OrbitPatrolFinding) -> some View {
        let sevColor: Color = {
            switch finding.severity {
            case .p0: return palette.danger
            case .p1: return palette.warning
            case .p2: return palette.fgSecondary
            }
        }()

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(finding.severity.rawValue)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(sevColor)

                Button {
                    onJumpToFileLine(finding.filePath, finding.startLine, finding.endLine)
                } label: {
                    Text(OrbitPatrolReportModel.formatLocation(finding))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .underline()
                        .lineLimit(1)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(OrbitL10n.tr("Fix")) {
                    let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(finding: finding)
                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                }
                .controlSize(.mini)
            }

            Text(finding.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            if !finding.summary.isEmpty {
                Text(finding.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
            }
        }
        .padding(8)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
