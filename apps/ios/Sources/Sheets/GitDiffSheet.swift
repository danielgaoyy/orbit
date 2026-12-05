import SwiftUI
import UIKit

// MARK: - Git Review Sheet & Inspector (H-41, H-47, H-35)

struct GitDiffSheet: View {
    @ObservedObject var store: OrbitIosStore
    var targetHostId: String? = nil
    var targetRootCwd: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        GitDiffWorkspacePanel(
            store: store,
            isModalSheet: true,
            targetHostId: targetHostId,
            targetRootCwd: targetRootCwd,
            onClose: { dismiss() }
        )
        .background(palette.canvas.ignoresSafeArea())
    }
}

struct GitDiffInspectorView: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        GitDiffWorkspacePanel(
            store: store,
            isModalSheet: false,
            onClose: {
                OrbitMotion.withResolvedAnimation(OrbitMotion.panel) {
                    store.isPadDiffInspectorVisible = false
                }
            }
        )
        .background(palette.drawer)
    }
}

// MARK: - Heuristics & Strict Typed-Filename Discard Gate

private enum GitDiffHeuristics {
    static let lockfileNames: Set<String> = [
        "cargo.lock",
        "package-lock.json",
        "pnpm-lock.yaml",
        "yarn.lock",
        "podfile.lock",
        "bun.lock",
        "bun.lockb",
        "gemfile.lock",
        "composer.lock"
    ]

    static func shouldAutoCollapse(path: String) -> Bool {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let lowerPath = normalized.lowercased()
        let baseName = OrbitPathLogic.basename(normalized).lowercased()

        if lockfileNames.contains(baseName) {
            return true
        }
        if lowerPath.contains("uniffi") {
            return true
        }
        if lowerPath.hasPrefix("generated/") || lowerPath.contains("/generated/") {
            return true
        }
        if lowerPath.hasSuffix(".pbxproj") {
            return true
        }
        return false
    }

    /// Strict typed-filename confirmation gate for destructive `git discard` (H-41):
    /// requires typing either the exact target path or its exact basename, strictly preserving
    /// literal trailing whitespace (never trimming user input).
    static func matchesDiscardConfirmation(targetPath: String, userInput: String) -> Bool {
        guard !targetPath.isEmpty,
              !userInput.isEmpty,
              !targetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if userInput == targetPath {
            return true
        }
        let base = exactBasename(targetPath)
        return !base.isEmpty && userInput == base
    }

    static func exactBasename(_ path: String) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        if let slashIdx = normalized.lastIndex(of: "/") {
            return String(normalized[normalized.index(after: slashIdx)...])
        }
        return normalized
    }
}

// MARK: - Shared Git Review Workspace Panel

private struct GitDiffWorkspacePanel: View {
    @ObservedObject var store: OrbitIosStore
    @ObservedObject private var stageState: OrbitStageStreamState
    let isModalSheet: Bool
    let targetHostId: String?
    let targetRootCwd: String?
    let onClose: () -> Void

    @Environment(\.orbitPalette) private var palette

    // Scoped Git Review & Race-Guard State (H-41, H-47)
    @State private var reviewGeneration: UInt64 = 0
    @State private var activeScope: OrbitHostRequestScope? = nil
    @State private var scopedCwd: String = ""
    @State private var confirmedUnstagedReview: FfiGitReview? = nil
    @State private var confirmedStagedReview: FfiGitReview? = nil
    @State private var lastConfirmedCwdEpoch: UInt64 = 0
    @State private var isLoadingDiff: Bool = false
    @State private var isReverifyingDiff: Bool = false
    @State private var diffUnverified: Bool = false
    @State private var diffVerificationError: String?

    // Scoped Collab Metadata (PR, Stashes, Conflicts, Rebase)
    @State private var collabMetadataGeneration: UInt64 = 0
    @State private var scopedPrStatus: GitPrStatus? = nil
    @State private var scopedStashes: [GitStashEntry] = []
    @State private var scopedConflicts: [GitConflictFile] = []
    @State private var scopedRebaseStatus: GitRebaseStatus? = nil
    @State private var refreshTask: Task<Void, Never>? = nil

    private enum ActiveInlinePanel: Hashable, Identifiable {
        var id: Self { self }

        case commit
        case push
        case pr
        case stash
        case discard(path: String)
    }

    @State private var activePanel: ActiveInlinePanel? = nil
    @State private var isMutating: Bool = false
    @State private var localError: String? = nil
    @State private var expandedOverrides: [String: Bool] = [:]

    // Commit Form State
    @State private var commitMessage: String = ""
    @State private var commitAmend: Bool = false
    @State private var isGeneratingCommitMsg: Bool = false

    // Push Form State (H-41)
    @State private var pushRemoteInput: String = ""
    @State private var pushBranchInput: String = ""
    @State private var pushSetUpstream: Bool = false

    // PR Form State
    @State private var prTitleInput: String = ""
    @State private var prBodyInput: String = ""
    @State private var prBaseBranch: String = "main"
    @State private var prDraft: Bool = false

    // Stash Form State
    @State private var stashMessageInput: String = ""
    @State private var stashIncludeUntracked: Bool = true
    @State private var dropConfirmEntry: GitStashEntry? = nil

    // Typed-Filename Discard State (H-41)
    @State private var discardConfirmInput: String = ""
    @State private var discardIncludeUntracked: Bool = false

    // Branch Creation Alert
    @State private var isBranchAlertPresented: Bool = false
    @State private var newBranchName: String = ""

    init(
        store: OrbitIosStore,
        isModalSheet: Bool,
        targetHostId: String? = nil,
        targetRootCwd: String? = nil,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self._stageState = ObservedObject(wrappedValue: store.stageState)
        self.isModalSheet = isModalSheet
        self.targetHostId = targetHostId
        self.targetRootCwd = targetRootCwd
        self.onClose = onClose
    }

    private var currentTargetHostId: String {
        if let targetHostId, !targetHostId.isEmpty { return targetHostId }
        return store.selectedHostId ?? ""
    }

    private var requestedCwd: String {
        if let targetRootCwd, !targetRootCwd.isEmpty { return targetRootCwd }
        return currentTargetHostId == store.selectedHostId ? store.activeCwd : "~"
    }

    private var currentTargetCwd: String {
        scopedCwd.isEmpty ? requestedCwd : scopedCwd
    }

    private var matchesStoreTarget: Bool {
        store.selectedHostId == currentTargetHostId
            && OrbitPathLogic.areCanonicalPathsEqual(store.activeCwd, currentTargetCwd)
    }

    private func captureTargetScope() -> OrbitHostRequestScope? {
        store.captureHostScope(hostId: currentTargetHostId.isEmpty ? nil : currentTargetHostId)
    }

    private var matchedStoreGitReview: FfiGitReview? {
        guard let review = store.gitReview,
              !currentTargetHostId.isEmpty,
              review.hostId == currentTargetHostId,
              OrbitPathLogic.areCanonicalPathsEqual(review.cwd, currentTargetCwd) else {
            return nil
        }
        return review
    }

    private var activeReview: FfiGitReview? {
        switch store.gitReviewScope {
        case .staged:
            return confirmedStagedReview ?? confirmedUnstagedReview ?? matchedStoreGitReview
        case .workingTree, .all:
            return confirmedUnstagedReview ?? confirmedStagedReview ?? matchedStoreGitReview
        }
    }

    private var effectiveDiffFiles: [FfiDiffFile] {
        let unstaged = confirmedUnstagedReview
        let staged = confirmedStagedReview

        func syntheticEntry(for entry: FfiGitFileEntry) -> FfiDiffFile {
            let label = entry.untracked
                ? OrbitL10n.tr("Untracked file — stage or open in Files to preview")
                : OrbitL10n.fmt("Changed file (%@)", entry.status)
            return FfiDiffFile(
                path: entry.path,
                additions: entry.untracked ? 1 : 0,
                deletions: 0,
                lines: [
                    FfiDiffLine(
                        kind: .hunkHeader,
                        oldLine: nil,
                        newLine: nil,
                        content: label
                    )
                ]
            )
        }

        if unstaged == nil && staged == nil {
            if matchedStoreGitReview != nil {
                return store.effectiveGitDiffFiles(for: store.gitReviewScope)
            }
            return []
        }

        switch store.gitReviewScope {
        case .staged:
            let base = staged?.diffFiles ?? []
            var seen = Set(base.map(\.path))
            var merged = base
            for entry in (staged?.changedFiles ?? unstaged?.changedFiles ?? []) where entry.staged && !seen.contains(entry.path) {
                seen.insert(entry.path)
                merged.append(syntheticEntry(for: entry))
            }
            return merged

        case .workingTree:
            let base = unstaged?.diffFiles ?? []
            var seen = Set(base.map(\.path))
            var merged = base
            for entry in (unstaged?.changedFiles ?? staged?.changedFiles ?? []) where (!entry.staged || entry.untracked) && !seen.contains(entry.path) {
                seen.insert(entry.path)
                merged.append(syntheticEntry(for: entry))
            }
            return merged

        case .all:
            var mergedByPath: [String: FfiDiffFile] = [:]
            var orderedPaths: [String] = []
            for file in (unstaged?.diffFiles ?? []) {
                mergedByPath[file.path] = file
                orderedPaths.append(file.path)
            }
            for file in (staged?.diffFiles ?? []) {
                if let existing = mergedByPath[file.path] {
                    mergedByPath[file.path] = FfiDiffFile(
                        path: file.path,
                        additions: existing.additions + file.additions,
                        deletions: existing.deletions + file.deletions,
                        lines: existing.lines + file.lines
                    )
                } else {
                    mergedByPath[file.path] = file
                    orderedPaths.append(file.path)
                }
            }
            for entry in (unstaged?.changedFiles ?? staged?.changedFiles ?? []) where mergedByPath[entry.path] == nil {
                mergedByPath[entry.path] = syntheticEntry(for: entry)
                orderedPaths.append(entry.path)
            }
            let out = orderedPaths.compactMap { mergedByPath[$0] }
            if out.isEmpty, matchesStoreTarget, let sessionDiffs = store.agentStage?.sessionTurnDiffs, !sessionDiffs.isEmpty {
                return sessionDiffs
            }
            return out
        }
    }

    private var trimmedFilterQuery: String {
        store.diffFileFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredDiffFiles: [FfiDiffFile] {
        let q = trimmedFilterQuery.lowercased()
        guard !q.isEmpty else { return effectiveDiffFiles }
        return effectiveDiffFiles.filter { file in
            file.path.lowercased().contains(q)
                || OrbitPathLogic.basename(file.path).lowercased().contains(q)
        }
    }

    private var areAnyFilteredFilesExpanded: Bool {
        filteredDiffFiles.contains(where: { isFileExpanded($0.path) })
    }

    private var totalChangedCount: Int {
        max(effectiveDiffFiles.count, activeReview?.changedFiles.count ?? 0)
    }

    private var displayedError: String? {
        if let err = localError, !err.isEmpty { return err }
        if matchesStoreTarget, let err = store.gitWriteError, !err.isEmpty { return err }
        return nil
    }

    private func isFileExpanded(_ path: String) -> Bool {
        if let explicit = expandedOverrides[path] {
            return explicit
        }
        return !GitDiffHeuristics.shouldAutoCollapse(path: path)
    }

    private func isUntrackedPath(_ path: String) -> Bool {
        let entries = activeReview?.changedFiles ?? []
        return entries.contains(where: { $0.path == path && ($0.untracked || $0.status.contains("?")) })
    }

    private func toggleAllFilteredFiles() {
        OrbitHaptics.trigger(.selection)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
            if areAnyFilteredFilesExpanded {
                for file in filteredDiffFiles {
                    expandedOverrides[file.path] = false
                }
            } else {
                let hasNonGenerated = filteredDiffFiles.contains {
                    !GitDiffHeuristics.shouldAutoCollapse(path: $0.path)
                }
                for file in filteredDiffFiles {
                    expandedOverrides[file.path] = hasNonGenerated
                        ? !GitDiffHeuristics.shouldAutoCollapse(path: file.path)
                        : true
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            branchAndStagedControls
            gitWriteActionsBar

            if let rebase = scopedRebaseStatus, rebase.inProgress {
                rebaseProgressBanner(rebase)
            }
            if !scopedConflicts.isEmpty {
                conflictsBanner
            }
            if let pr = scopedPrStatus, pr.availability == .available, let num = pr.number {
                openPrStatusBanner(pr, number: num)
            }
            if let err = displayedError {
                errorBanner(err)
            }

            if diffUnverified && !effectiveDiffFiles.isEmpty {
                HStack {
                    Text(diffVerificationError ?? OrbitL10n.tr("Diff could not be verified"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.warning)
                    Spacer()
                    Button(OrbitL10n.tr("Retry")) {
                        Task { await refreshScopedGitReview(triggerRemote: true) }
                    }
                    .frame(minHeight: OrbitSpacing.hitTarget)
                }
                .padding(.horizontal, OrbitSpacing.lg)
            }

            OrbitHairline()
            diffScrollBody
        }
        .onAppear { resetScopedReview() }
        .onDisappear {
            collabMetadataGeneration &+= 1
            reviewGeneration &+= 1
            activeScope = nil
            refreshTask?.cancel()
            refreshTask = nil
        }
        .onChange(of: store.hostSelectionEpoch) { _ in resetScopedReview() }
        .onChange(of: targetHostId) { _ in resetScopedReview() }
        .onChange(of: requestedCwd) { newCwd in
            guard newCwd != scopedCwd else { return }
            resetScopedReview()
        }
        .onChange(of: store.gitReviewScope) { _ in
            refreshTask?.cancel()
            refreshTask = Task {
                await refreshScopedGitReview(triggerRemote: true)
            }
        }
        .alert(OrbitL10n.tr("Create & Checkout Branch"), isPresented: $isBranchAlertPresented) {
            TextField(OrbitL10n.tr("feat/my-branch"), text: $newBranchName)
            Button(OrbitL10n.tr("Create")) {
                let name = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    let sanitized = name
                        .replacingOccurrences(of: " ", with: "-")
                        .replacingOccurrences(of: "\n", with: "")
                        .replacingOccurrences(of: "\r", with: "")
                    let shellEscaped = sanitized.replacingOccurrences(of: "'", with: "'\\''")
                    runScopedGitCommandInTerminal("checkout -b '\(shellEscaped)'")
                }
                newBranchName = ""
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { newBranchName = "" }
        }
        .sheet(item: $activePanel) { panel in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: OrbitSpacing.sm) {
                    if let err = displayedError {
                        errorBanner(err)
                    }
                    inlineActionPanel(panel)
                }
                .padding(OrbitSpacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .presentationDetents([.large])
            .interactiveDismissDisabled(isMutating)
            .environment(\.orbitPalette, palette)
            .confirmationDialog(
                OrbitL10n.tr("Drop this stash permanently?"),
                isPresented: Binding(
                    get: { dropConfirmEntry != nil },
                    set: { if !$0 { dropConfirmEntry = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let entry = dropConfirmEntry {
                    Button(OrbitL10n.tr("Drop Stash"), role: .destructive) {
                        dropConfirmEntry = nil
                        Task { await dropStashScoped(entry) }
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    dropConfirmEntry = nil
                }
            } message: {
                if let entry = dropConfirmEntry {
                    Text(entry.message.isEmpty ? entry.stashRef : "\(entry.stashRef): \(entry.message)")
                }
            }
        }
    }

    // MARK: - Clean Single Header

    private var headerBar: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(OrbitL10n.tr("Git Review"))
                .font(OrbitTypography.title)
                .foregroundStyle(palette.fgPrimary)

            if isReverifyingDiff || isMutating {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 13)
            }

            Spacer()

            if isModalSheet {
                Button(action: onClose) {
                    Text(OrbitL10n.tr("Done"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Close Git Review"))
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .frame(height: 50)
    }

    // MARK: - Branch + Ahead/Behind + Scope Switcher + Filter

    private var branchAndStagedControls: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                HStack(spacing: OrbitSpacing.xs) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.primary)

                    Text(activeReview?.branch ?? (matchesStoreTarget ? store.activeGitBranch : nil) ?? "HEAD")
                        .font(OrbitTypography.code(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                }
                .padding(.horizontal, OrbitSpacing.sm + 2)
                .padding(.vertical, 4)
                .background(palette.subtleFill)
                .clipShape(Capsule())

                if let ahead = activeReview?.ahead, let behind = activeReview?.behind, (ahead > 0 || behind > 0) {
                    HStack(spacing: OrbitSpacing.xs) {
                        if ahead > 0 {
                            Text("↑\(ahead)")
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.added)
                        }
                        if behind > 0 {
                            Text("↓\(behind)")
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.warning)
                        }
                    }
                }

                Spacer()

                Text(OrbitL10n.fmt("%d files", effectiveDiffFiles.count))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .monospacedDigit()
            }

            // Segmented Unstaged / Staged / All Changes Toggle
            HStack(spacing: OrbitSpacing.xs) {
                ForEach(OrbitGitReviewScope.allCases) { scope in
                    stagedSegmentButton(title: scope.label, isSelected: store.gitReviewScope == scope) {
                        OrbitHaptics.trigger(.selection)
                        store.setGitReviewScope(scope)
                    }
                }
            }
            .padding(3)
            .background(palette.subtleFill)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )

            // File Filter + Collapse/Expand Toggle
            if !effectiveDiffFiles.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "magnifyingglass")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.fgMuted)

                        TextField(OrbitL10n.tr("Filter modified files…"), text: $store.diffFileFilterQuery)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)

                        if !store.diffFileFilterQuery.isEmpty {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                store.diffFileFilterQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(OrbitTypography.iconSmall)
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Clear Diff File Filter"))
                        }
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.xs)
                    .frame(height: 36)
                    .background(palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )

                    Button {
                        toggleAllFilteredFiles()
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            Image(
                                systemName: areAnyFilteredFilesExpanded
                                    ? "rectangle.compress.vertical"
                                    : "rectangle.expand.vertical"
                            )
                            .font(OrbitTypography.iconMicro)
                            Text(areAnyFilteredFilesExpanded ? OrbitL10n.tr("Collapse") : OrbitL10n.tr("Expand"))
                                .font(OrbitTypography.meta(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.sm + 2)
                        .frame(height: 36)
                        .background(palette.subtleFill)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.bottom, OrbitSpacing.sm)
    }

    private func stagedSegmentButton(
        title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(OrbitTypography.subhead(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? palette.elevated : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Git Write Actions Strip (Stage/Unstage, Commit, Push, Stash, PR, Branch)

    private var gitWriteActionsBar: some View {
        let stashes = scopedStashes
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if store.gitReviewScope == .staged {
                    gitActionChip(OrbitL10n.tr("Unstage All"), icon: "minus.circle", active: false) {
                        Task { await stageOrUnstageScoped(paths: [], all: true, unstage: true) }
                    }
                    .disabled(totalChangedCount == 0)
                } else {
                    gitActionChip(OrbitL10n.tr("Stage All"), icon: "plus.circle", active: false) {
                        Task { await stageOrUnstageScoped(paths: [], all: true, unstage: false) }
                    }
                    .disabled(totalChangedCount == 0)
                }

                gitActionChip(
                    OrbitL10n.tr("Commit"),
                    icon: "checkmark.circle",
                    active: activePanel == .commit
                ) {
                    togglePanel(.commit)
                }

                gitActionChip(
                    OrbitL10n.tr("Push"),
                    icon: "arrow.up.circle",
                    active: activePanel == .push
                ) {
                    if activePanel != .push && pushBranchInput.isEmpty {
                        pushBranchInput = activeReview?.branch ?? ""
                    }
                    togglePanel(.push)
                }

                gitActionChip(
                    stashes.isEmpty ? OrbitL10n.tr("Stash") : "\(OrbitL10n.tr("Stash")) (\(stashes.count))",
                    icon: "tray.and.arrow.down",
                    active: activePanel == .stash
                ) {
                    togglePanel(.stash)
                    if activePanel == .stash {
                        Task { await refreshScopedCollabMetadata() }
                    }
                }

                gitActionChip(
                    OrbitL10n.tr("PR"),
                    icon: "arrow.triangle.pull",
                    active: activePanel == .pr
                ) {
                    togglePanel(.pr)
                    if activePanel == .pr {
                        Task { await refreshScopedCollabMetadata() }
                    }
                }

                Menu {
                    Button(OrbitL10n.tr("New Branch…")) {
                        isBranchAlertPresented = true
                    }
                    Button(OrbitL10n.tr("Checkout main")) {
                        runScopedGitCommandInTerminal("checkout main")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .semibold))
                        Text(OrbitL10n.tr("Branch"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 34)
                    .background(palette.subtleFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.bottom, OrbitSpacing.xs)
        }
        .disabled(isMutating || store.gitWriteBusy)
        .opacity((isMutating || store.gitWriteBusy) ? 0.65 : 1.0)
    }

    private func togglePanel(_ target: ActiveInlinePanel) {
        OrbitHaptics.trigger(.selection)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
            activePanel = (activePanel == target) ? nil : target
        }
    }

    private func gitActionChip(
        _ title: String,
        icon: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(OrbitTypography.meta(.semibold))
            }
            .foregroundStyle(active ? palette.onPrimary : palette.fgPrimary)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(active ? palette.primary : palette.subtleFill, in: Capsule())
            .overlay(
                Capsule().strokeBorder(active ? Color.clear : palette.hairline, lineWidth: 0.5)
            )
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Inline Action Panels (Push, Typed-Filename Discard, Commit, Stash, PR)

    @ViewBuilder
    private func inlineActionPanel(_ panel: ActiveInlinePanel) -> some View {
        switch panel {
        case .push:
            pushInlineCard
        case let .discard(path):
            discardConfirmationCard(targetPath: path)
        case .commit:
            commitInlineCard
        case .stash:
            stashInlineCard
        case .pr:
            prInlineCard
        }
    }

    private var pushInlineCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Push Commits"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    activePanel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: OrbitSpacing.sm) {
                TextField(OrbitL10n.tr("Remote (origin)"), text: $pushRemoteInput)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                TextField(OrbitL10n.tr("Branch (current)"), text: $pushBranchInput)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: OrbitSpacing.sm) {
                Toggle(OrbitL10n.tr("Set upstream (-u)"), isOn: $pushSetUpstream)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .tint(palette.direct)

                Button {
                    Task { await runGitPushScoped() }
                } label: {
                    HStack(spacing: 5) {
                        if isMutating {
                            OrbitSpinnerRingView(color: palette.onPrimary, size: 12)
                        }
                        Text(OrbitL10n.tr("Push"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(height: 34)
                    .background(palette.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isMutating)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    private func discardConfirmationCard(targetPath: String) -> some View {
        let expectedBase = GitDiffHeuristics.exactBasename(targetPath)
        let matchesExact = GitDiffHeuristics.matchesDiscardConfirmation(
            targetPath: targetPath,
            userInput: discardConfirmInput
        )

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.danger)
                Text(OrbitL10n.tr("Discard Local Changes"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                Spacer()
            }

            Text(OrbitL10n.fmt("Type \"%@\" (exact filename) to permanently discard changes to %@.", expectedBase, targetPath))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgPrimary)

            TextField(expectedBase, text: $discardConfirmInput)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .frame(height: 38)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(matchesExact ? palette.danger : palette.hairline, lineWidth: 1)
                )

            Toggle(OrbitL10n.tr("Delete untracked file"), isOn: $discardIncludeUntracked)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .tint(palette.danger)

            HStack(spacing: OrbitSpacing.sm) {
                Spacer()
                Button {
                    activePanel = nil
                    discardConfirmInput = ""
                    discardIncludeUntracked = false
                } label: {
                    Text(OrbitL10n.tr("Cancel"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 34)
                        .background(palette.elevated, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        await runGitDiscardScoped(
                            path: targetPath,
                            includeUntracked: discardIncludeUntracked
                        )
                    }
                } label: {
                    Text(OrbitL10n.tr("Discard File"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 34)
                        .background(
                            (matchesExact && !isMutating) ? palette.danger : palette.danger.opacity(0.35),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(!matchesExact || isMutating)
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.danger.opacity(0.35), lineWidth: 0.75)
        )
    }

    private var commitInlineCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Commit Changes"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    Task { await generateCommitMessageScoped() }
                } label: {
                    HStack(spacing: 4) {
                        if isGeneratingCommitMsg {
                            OrbitSpinnerRingView(color: palette.primary, size: 11)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(OrbitL10n.tr("Generate"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isGeneratingCommitMsg || isMutating)
            }

            TextEditor(text: $commitMessage)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 72, maxHeight: 120)
                .padding(8)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

            HStack(spacing: OrbitSpacing.sm) {
                Toggle(OrbitL10n.tr("Amend"), isOn: $commitAmend)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .tint(palette.primary)

                Button {
                    Task { await runGitCommitScoped() }
                } label: {
                    Text(OrbitL10n.tr("Commit"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 34)
                        .background(
                            commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating
                                ? palette.fgMuted.opacity(0.4)
                                : palette.primary,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    private var stashInlineCard: some View {
        let stashes = scopedStashes
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Stash"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    activePanel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: OrbitSpacing.sm) {
                TextField(OrbitL10n.tr("Optional stash message"), text: $stashMessageInput)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button {
                    Task { await saveStashScoped() }
                } label: {
                    Text(OrbitL10n.tr("Save"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 34)
                        .background(
                            (totalChangedCount == 0 || isMutating) ? palette.fgMuted.opacity(0.4) : palette.primary,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(totalChangedCount == 0 || isMutating)
            }

            Toggle(OrbitL10n.tr("Include untracked files"), isOn: $stashIncludeUntracked)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .tint(palette.direct)

            if !stashes.isEmpty {
                OrbitHairline()
                VStack(spacing: OrbitSpacing.xs) {
                    ForEach(stashes.prefix(8), id: \.stashRef) { entry in
                        HStack(spacing: OrbitSpacing.sm) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.message.isEmpty ? entry.stashRef : entry.message)
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(
                                    (entry.branch ?? "").isEmpty
                                        ? entry.stashRef
                                        : "\(entry.stashRef) · \(entry.branch ?? "")"
                                )
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Button(OrbitL10n.tr("Pop")) {
                                Task { await applyStashScoped(entry, pop: true) }
                            }
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .buttonStyle(.plain)

                            Button(OrbitL10n.tr("Apply")) {
                                Task { await applyStashScoped(entry, pop: false) }
                            }
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .buttonStyle(.plain)

                            Button {
                                dropConfirmEntry = entry
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(palette.danger)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Drop Stash"))
                        }
                        .padding(.vertical, 3)
                    }
                }
            } else {
                Text(OrbitL10n.tr("No stashes in this repository."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    private var prInlineCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Create Pull Request"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    activePanel = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }

            TextField(OrbitL10n.tr("PR title"), text: $prTitleInput)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            TextField(OrbitL10n.tr("Base branch (e.g. main)"), text: $prBaseBranch)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            TextEditor(text: $prBodyInput)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 64, maxHeight: 110)
                .padding(8)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack {
                Toggle(OrbitL10n.tr("Draft PR"), isOn: $prDraft)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .tint(palette.primary)

                Button {
                    Task { await createPrScoped() }
                } label: {
                    Text(OrbitL10n.tr("Create PR"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 34)
                        .background(
                            prTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating
                                ? palette.fgMuted.opacity(0.4)
                                : palette.primary,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(prTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    // MARK: - Status Banners

    private func errorBanner(_ err: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.danger)
            Text(err)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.danger)
                .lineLimit(2)
            Spacer()
            Button {
                localError = nil
                store.gitWriteError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 6)
        .background(palette.danger.opacity(0.08))
    }

    private func openPrStatusBanner(_ pr: GitPrStatus, number: UInt64) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: "arrow.triangle.pull")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.direct)

            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.fmt("PR #%@ · %@", String(number), pr.title ?? ""))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if pr.passingChecks > 0 {
                        Text("✓\(pr.passingChecks)").foregroundStyle(palette.direct)
                    }
                    if pr.failingChecks > 0 {
                        Text("✕\(pr.failingChecks)").foregroundStyle(palette.danger)
                    }
                    if pr.pendingChecks > 0 {
                        Text("•\(pr.pendingChecks)").foregroundStyle(palette.warning)
                    }
                    if let decision = pr.reviewDecision, !decision.isEmpty {
                        Text(decision).foregroundStyle(palette.fgMuted)
                    }
                }
                .font(.system(size: 11, weight: .medium))
            }

            Spacer(minLength: 4)

            if let urlStr = pr.url, let url = URL(string: urlStr) {
                Button(OrbitL10n.tr("Open")) {
                    OrbitHaptics.trigger(.selection)
                    OrbitExternalLinkRouter.open(url)
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.accentSky)
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        OrbitExternalLinkRouter.open(url, mode: .externalBrowser)
                    } label: {
                        Label(OrbitL10n.tr("Open in Browser"), systemImage: "safari")
                    }
                    Button {
                        UIPasteboard.general.string = urlStr
                        OrbitHaptics.trigger(.selection)
                        store.showToast(OrbitL10n.tr("Link copied"))
                    } label: {
                        Label(OrbitL10n.tr("Copy Link"), systemImage: "doc.on.doc")
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 8)
        .background(palette.recessed)
    }

    private func rebaseProgressBanner(_ rebase: GitRebaseStatus) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.warning)
            Text(OrbitL10n.tr("Rebase in Progress"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgPrimary)
            Spacer()
            Button(OrbitL10n.tr("Continue")) { Task { await performRebaseActionScoped("continue") } }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.direct)
            Button(OrbitL10n.tr("Skip")) { Task { await performRebaseActionScoped("skip") } }
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
            Button(OrbitL10n.tr("Abort")) { Task { await performRebaseActionScoped("abort") } }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.danger)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 8)
        .background(palette.warning.opacity(0.10))
    }

    private var conflictsBanner: some View {
        let conflicts = scopedConflicts
        return VStack(alignment: .leading, spacing: 6) {
            Text("\(OrbitL10n.tr("Merge Conflicts")) (\(conflicts.count))")
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.danger)
            ForEach(conflicts.prefix(4), id: \.path) { file in
                HStack(spacing: 6) {
                    Text(OrbitPathLogic.basename(file.path))
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Spacer()
                    Button(OrbitL10n.tr("Keep Ours")) {
                        Task { await resolveConflictScoped(file: file, resolution: .ours) }
                    }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.accentSky)
                    Button(OrbitL10n.tr("Keep Theirs")) {
                        Task { await resolveConflictScoped(file: file, resolution: .theirs) }
                    }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.warning)
                    Button(OrbitL10n.tr("Keep Both")) {
                        Task { await resolveConflictScoped(file: file, resolution: .both) }
                    }
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(palette.fgSecondary)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 8)
        .background(palette.danger.opacity(0.08))
    }

    // MARK: - Virtualized Diff Stream

    private var diffScrollBody: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !filteredDiffFiles.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: OrbitSpacing.xs) {
                            ForEach(filteredDiffFiles, id: \.path) { file in
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    expandedOverrides[file.path] = true
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                                        proxy.scrollTo("diff-file-\(file.path)", anchor: .top)
                                    }
                                } label: {
                                    HStack(spacing: OrbitSpacing.xs) {
                                        Text(OrbitPathLogic.basename(file.path))
                                            .font(OrbitTypography.code(.medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)

                                        if file.additions > 0 {
                                            Text("+\(file.additions)")
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(palette.added)
                                        }
                                        if file.deletions > 0 {
                                            Text("-\(file.deletions)")
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(palette.removed)
                                        }
                                    }
                                    .padding(.horizontal, OrbitSpacing.sm + 2)
                                    .padding(.vertical, 6)
                                    .background(palette.elevated)
                                    .clipShape(Capsule())
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.xs)
                    }
                    OrbitHairline()
                }

                if isLoadingDiff && effectiveDiffFiles.isEmpty {
                    VStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                        Text(OrbitL10n.tr("Loading diff…"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if effectiveDiffFiles.isEmpty {
                    if diffUnverified || !hasConfirmedDiff {
                        unverifiedDiffState
                    } else {
                        cleanTreeZeroState
                    }
                } else if filteredDiffFiles.isEmpty {
                    filteredZeroState
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: OrbitSpacing.md) {
                            ForEach(filteredDiffFiles, id: \.path) { file in
                                DiffFileSectionCard(
                                    store: store,
                                    file: file,
                                    isExpanded: isFileExpanded(file.path),
                                    isAutoCollapsedKind: GitDiffHeuristics.shouldAutoCollapse(path: file.path),
                                    isStagedScope: store.gitReviewScope == .staged,
                                    onToggleExpand: {
                                        OrbitHaptics.trigger(.selection)
                                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                                            expandedOverrides[file.path] = !isFileExpanded(file.path)
                                        }
                                    },
                                    onJumpToHunk: { hunkOffset in
                                        OrbitHaptics.trigger(.selection)
                                        expandedOverrides[file.path] = true
                                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                                            proxy.scrollTo("diff-hunk-\(file.path)-\(hunkOffset)", anchor: .top)
                                        }
                                    },
                                    onOpenInFiles: {
                                        store.openWorkspaceFiles(
                                            initialPath: file.path, hostId: currentTargetHostId, rootCwd: currentTargetCwd
                                        )
                                    },
                                    onStageToggle: {
                                        Task {
                                            await stageOrUnstageScoped(
                                                paths: [file.path],
                                                all: false,
                                                unstage: store.gitReviewScope == .staged
                                            )
                                        }
                                    },
                                    onRequestDiscard: store.gitReviewScope != .staged ? {
                                        OrbitHaptics.trigger(.warning)
                                        discardConfirmInput = ""
                                        discardIncludeUntracked = isUntrackedPath(file.path)
                                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                                            activePanel = .discard(path: file.path)
                                        }
                                    } : nil
                                )
                                .id("diff-file-\(file.path)")
                            }
                        }
                        .padding(OrbitSpacing.lg)
                    }
                    .refreshable {
                        OrbitHaptics.trigger(.selection)
                        await refreshScopedGitReview(triggerRemote: true)
                        await refreshScopedCollabMetadata()
                    }
                    .onAppear {
                        jumpToRequestedDiffFileIfNeeded(proxy: proxy)
                    }
                    .onChange(of: store.jumpToDiffFilePath) { _ in
                        jumpToRequestedDiffFileIfNeeded(proxy: proxy)
                    }
                }
            }
        }
    }

    private func jumpToRequestedDiffFileIfNeeded(proxy: ScrollViewProxy) {
        guard let jump = store.jumpToDiffFilePath else { return }
        expandedOverrides[jump] = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                proxy.scrollTo("diff-file-\(jump)", anchor: .top)
            }
            store.jumpToDiffFilePath = nil
        }
    }

    private var hasConfirmedDiff: Bool {
        switch store.gitReviewScope {
        case .workingTree: return confirmedUnstagedReview != nil
        case .staged: return confirmedStagedReview != nil
        case .all: return confirmedUnstagedReview != nil && confirmedStagedReview != nil
        }
    }

    private var unverifiedDiffState: some View {
        VStack(spacing: OrbitSpacing.sm) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 24))
                .foregroundStyle(palette.warning)
            Text(OrbitL10n.tr("Diff could not be verified"))
                .font(OrbitTypography.body(.medium))
                .foregroundStyle(palette.fgPrimary)
            Text(diffVerificationError ?? OrbitL10n.tr("Tap Retry to refresh git status from the host."))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, OrbitSpacing.xl)
            Button {
                Task { await refreshScopedGitReview(triggerRemote: true) }
            } label: {
                Text(OrbitL10n.tr("Retry"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .frame(height: 38)
                    .background(palette.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filteredZeroState: some View {
        VStack(spacing: OrbitSpacing.sm) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(OrbitTypography.title)
                .foregroundStyle(palette.fgMuted)
            Text(OrbitL10n.tr("No matching files"))
                .font(OrbitTypography.body(.medium))
                .foregroundStyle(palette.fgPrimary)
            Text(OrbitL10n.fmt("No modified files match \"%@\".", trimmedFilterQuery))
                .orbitSubheadStyle()
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, OrbitSpacing.xl)

            Button {
                OrbitHaptics.trigger(.selection)
                store.diffFileFilterQuery = ""
            } label: {
                Text(OrbitL10n.tr("Clear Filter"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cleanTreeZeroState: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: OrbitSpacing.sm) {
                    Spacer(minLength: OrbitSpacing.xl)
                    Image(systemName: "checkmark.circle")
                        .font(OrbitTypography.title)
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("Working tree clean"))
                        .font(OrbitTypography.body(.medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(cleanTreeSubtitle)
                        .orbitSubheadStyle()
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, OrbitSpacing.xl)
                    Spacer(minLength: OrbitSpacing.xl)
                }
                .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
            .refreshable {
                OrbitHaptics.trigger(.selection)
                await refreshScopedGitReview(triggerRemote: true)
                await refreshScopedCollabMetadata()
            }
        }
    }

    private var cleanTreeSubtitle: String {
        let dir = OrbitFormatters.compactPath(currentTargetCwd)
        switch store.gitReviewScope {
        case .staged: return OrbitL10n.fmt("No staged changes in %@.", dir)
        case .workingTree: return OrbitL10n.fmt("No unstaged modifications in %@.", dir)
        case .all: return OrbitL10n.fmt("No pending changes in %@.", dir)
        }
    }

    // MARK: - Scoped Race-Guarded Git Review Fetch & Mutations (H-41, H-47)

    private func runScopedGitCommandInTerminal(_ arguments: String) {
        guard !currentTargetHostId.isEmpty else { return }
        let hostId = currentTargetHostId
        let cwd = currentTargetCwd
        guard !cwd.isEmpty, !cwd.contains(where: \.isNewline) else { return }
        let escapedCwd = cwd.replacingOccurrences(of: "'", with: "'\\''")
        let shellCwd = cwd == "~" ? "~" : "'\(escapedCwd)'"
        onClose()
        store.openTerminal(inCwd: cwd, hostId: hostId)
        guard let scope = store.captureHostScope(hostId: hostId) else { return }
        Task {
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard store.isScopeCurrent(scope),
                  OrbitPathLogic.areCanonicalPathsEqual(store.activeCwd, cwd) else { return }
            _ = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                core.sendTerminalKeys(hostId: hid, keys: "git -C \(shellCwd) \(arguments)\r")
            }
        }
    }

    private func resetScopedReview() {
        refreshTask?.cancel()
        reviewGeneration &+= 1
        collabMetadataGeneration &+= 1
        activeScope = captureTargetScope()
        scopedCwd = requestedCwd
        confirmedUnstagedReview = nil
        confirmedStagedReview = nil
        lastConfirmedCwdEpoch = 0
        scopedPrStatus = nil
        scopedStashes = []
        scopedConflicts = []
        scopedRebaseStatus = nil
        activePanel = nil
        localError = nil
        diffUnverified = false
        isReverifyingDiff = false
        refreshTask = Task {
            await refreshScopedGitReview(triggerRemote: true)
            guard !Task.isCancelled else { return }
            await refreshScopedCollabMetadata()
        }
    }

    private func refreshScopedGitReview(triggerRemote: Bool) async {
        guard let scope = activeScope, store.isScopeCurrent(scope) else {
            diffUnverified = true
            diffVerificationError = OrbitL10n.tr("No host connected")
            return
        }
        let cwd = currentTargetCwd
        reviewGeneration &+= 1
        let expectedGen = reviewGeneration
        let targetScope = store.gitReviewScope
        let modes: [Bool]
        switch targetScope {
        case .workingTree: modes = [false]
        case .staged: modes = [true]
        case .all: modes = [false, true]
        }

        func isCurrent() -> Bool {
            !Task.isCancelled && expectedGen == reviewGeneration && store.isScopeCurrent(scope)
                && currentTargetHostId == scope.hostId && currentTargetCwd == cwd && requestedCwd == cwd
                && store.gitReviewScope == targetScope
        }

        isLoadingDiff = true
        diffUnverified = false
        diffVerificationError = nil
        defer {
            if expectedGen == reviewGeneration {
                isLoadingDiff = false
                isReverifyingDiff = false
            }
        }

        var baselines: [Bool: FfiGitReview] = [:]
        if triggerRemote {
            let dispatch = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
                let baseline = Dictionary(uniqueKeysWithValues: modes.map { staged in
                    (staged, core.gitReviewForMode(hostId: hid, cwd: cwd, path: nil, staged: staged))
                })
                core.fetchGitStatus(hostId: hid, cwd: cwd)
                for staged in modes {
                    core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: staged)
                }
                return baseline
            }
            guard isCurrent() else { return }
            switch dispatch {
            case let .success(value): baselines = value
            case let .failure(error):
                diffUnverified = true
                diffVerificationError = error
                return
            case .stale: return
            }
        }

        for attempt in 0..<8 {
            guard isCurrent() else { return }
            var anyPending = false

            for staged in modes {
                let outcome = await store.fetchGitReviewForMode(
                    hostId: scope.hostId, cwd: cwd, path: nil, staged: staged
                )
                guard isCurrent() else { return }
                switch outcome {
                case let .success(snapshot):
                    if let baseline = baselines[staged],
                       snapshot.lastDiffErrorRevision > baseline.lastDiffErrorRevision,
                       snapshot.diffRevision <= baseline.diffRevision {
                        diffUnverified = true
                        return
                    }
                    let statusIsFresh = snapshot.statusRevision > (baselines[staged]?.statusRevision ?? 0)
                    if statusIsFresh && !snapshot.isGitRepo && !snapshot.statusReverifyPending {
                        diffUnverified = true
                        diffVerificationError = OrbitL10n.tr("This directory is not a git repository.")
                        return
                    }
                    let diffIsFresh = snapshot.diffRevision > (baselines[staged]?.diffRevision ?? 0)
                    guard statusIsFresh, diffIsFresh else {
                        anyPending = true
                        continue
                    }
                    let result = applyGuardedSnapshot(snapshot, staged: staged)
                    if result.unverifiedError {
                        diffUnverified = true
                        return
                    }
                    anyPending = anyPending || result.pending
                case let .failure(error):
                    diffUnverified = true
                    diffVerificationError = error
                    return
                case .stale: return
                }
            }

            if !anyPending { return }
            isReverifyingDiff = true
            if attempt < 7 {
                do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
            }
        }
        guard isCurrent() else { return }
        diffUnverified = true
        diffVerificationError = OrbitL10n.tr("Timed out waiting for the host to verify the diff.")
    }

    private func applyGuardedSnapshot(_ snap: FfiGitReview, staged: Bool) -> (pending: Bool, unverifiedError: Bool) {
        // Reject snapshots from older cwd epochs
        if snap.cwdIdentityEpoch < lastConfirmedCwdEpoch {
            return (pending: true, unverifiedError: false)
        }
        if snap.statusReverifyPending || snap.diffInFlight {
            // Keep existing confirmed snapshot visible while host re-verifies diff
            return (pending: true, unverifiedError: false)
        }

        let hasDiffError = snap.lastDiffErrorRevision > snap.diffRevision
            || (snap.lastDiffErrorStatusRevision > 0 && snap.lastDiffErrorStatusRevision >= snap.statusRevision && snap.diffFiles.isEmpty && !snap.changedFiles.isEmpty)
        if hasDiffError {
            return (pending: false, unverifiedError: true)
        }

        lastConfirmedCwdEpoch = max(lastConfirmedCwdEpoch, snap.cwdIdentityEpoch)
        if staged {
            confirmedStagedReview = snap
        } else {
            confirmedUnstagedReview = snap
        }
        if matchesStoreTarget {
            store.applyGitReviewSnapshot(snap, stagedHint: staged)
        }
        return (pending: false, unverifiedError: false)
    }

    private func refreshScopedCollabMetadata() async {
        guard let activeScope, store.isScopeCurrent(activeScope) else { return }
        collabMetadataGeneration &+= 1
        let gen = collabMetadataGeneration
        let storeMetaGen = store.gitWriteMetadataGeneration
        let expectedCwd = currentTargetCwd
        guard let scope = store.captureHostScope(hostId: currentTargetHostId.isEmpty ? nil : currentTargetHostId) else { return }
        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            let pr = try? core.gitPrStatus(hostId: hid, cwd: expectedCwd)
            let stashes = (try? core.gitStashList(hostId: hid, cwd: expectedCwd))?.entries ?? []
            let conflicts = (try? core.gitConflicts(hostId: hid, cwd: expectedCwd))?.files ?? []
            let rebase = try? core.gitRebaseStatus(hostId: hid, cwd: expectedCwd)
            return (pr, stashes, conflicts, rebase)
        }
        guard !Task.isCancelled,
              collabMetadataGeneration == gen,
              store.gitWriteMetadataGeneration == storeMetaGen,
              store.isScopeCurrent(scope),
              currentTargetHostId == scope.hostId,
              OrbitPathLogic.areCanonicalPathsEqual(currentTargetCwd, expectedCwd),
              OrbitPathLogic.areCanonicalPathsEqual(requestedCwd, expectedCwd) else { return }
        if case let .success(fetched) = outcome {
            scopedPrStatus = fetched.0
            scopedStashes = fetched.1
            scopedConflicts = fetched.2
            scopedRebaseStatus = fetched.3
            if store.selectedHostId == scope.hostId,
               OrbitPathLogic.areCanonicalPathsEqual(store.activeCwd, expectedCwd) {
                store.gitPrStatus = fetched.0
                store.gitStashes = fetched.1
                store.gitConflicts = fetched.2
                store.gitRebaseStatus = fetched.3
            }
        }
    }

    private func isCurrentGitTarget(_ scope: OrbitHostRequestScope, cwd: String) -> Bool {
        !Task.isCancelled && activeScope == scope && store.isScopeCurrent(scope)
            && currentTargetHostId == scope.hostId && currentTargetCwd == cwd && requestedCwd == cwd
    }

    private func stageOrUnstageScoped(paths: [String], all: Bool, unstage: Bool) async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            if unstage {
                _ = try core.gitUnstagePaths(hostId: hid, cwd: cwd, paths: paths, all: all)
            } else {
                _ = try core.gitStagePaths(hostId: hid, cwd: cwd, paths: paths, all: all)
            }
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.selection)
            await refreshScopedGitReview(triggerRemote: true)
        }
    }

    private func runGitPushScoped() async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        let remote = pushRemoteInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = pushBranchInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let setUpstream = pushSetUpstream

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.gitPush(
            hostId: scope.hostId,
            cwd: cwd,
            remote: remote.isEmpty ? nil : remote,
            branch: branch.isEmpty ? nil : branch,
            setUpstream: setUpstream
        )
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case let .success(res):
            OrbitHaptics.trigger(.success)
            store.showToast(OrbitL10n.fmt("Pushed %@ to %@", res.branch, res.remote))
            activePanel = nil
            await refreshScopedGitReview(triggerRemote: true)
            if isCurrentGitTarget(scope, cwd: cwd) { await refreshScopedCollabMetadata() }
        }
    }

    private func runGitDiscardScoped(path: String, includeUntracked: Bool) async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.gitDiscardFiles(
            hostId: scope.hostId,
            cwd: cwd,
            paths: [path],
            includeUntracked: includeUntracked
        )
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.warning)
            store.showToast(OrbitL10n.fmt("Discarded %@", GitDiffHeuristics.exactBasename(path)))
            activePanel = nil
            discardConfirmInput = ""
            discardIncludeUntracked = false
            await refreshScopedGitReview(triggerRemote: true)
        }
    }

    private func generateCommitMessageScoped() async {
        guard !isGeneratingCommitMsg, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        let beforeDraft = commitMessage
        isGeneratingCommitMsg = true
        localError = nil
        defer { isGeneratingCommitMsg = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            try core.gitGenerateCommitMessage(hostId: hid, cwd: cwd)
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
        case let .success(gen):
            if commitMessage == beforeDraft {
                commitMessage = gen.message
            }
            OrbitHaptics.trigger(.selection)
        }
    }

    private func runGitCommitScoped() async {
        let cleanMsg = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMsg.isEmpty, !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        let amend = commitAmend

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            try core.gitCommit(hostId: hid, cwd: cwd, message: cleanMsg, amend: amend)
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case let .success(res):
            OrbitHaptics.trigger(.success)
            store.showToast(OrbitL10n.fmt("Committed %@", res.shortSha))
            commitMessage = ""
            commitAmend = false
            activePanel = nil
            await refreshScopedGitReview(triggerRemote: true)
            if isCurrentGitTarget(scope, cwd: cwd) { await refreshScopedCollabMetadata() }
        }
    }

    private func saveStashScoped() async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        let cleanMsg = stashMessageInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let includeUntracked = stashIncludeUntracked

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            _ = try core.gitStashSave(
                hostId: hid,
                cwd: cwd,
                message: cleanMsg.isEmpty ? nil : cleanMsg,
                includeUntracked: includeUntracked
            )
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.success)
            store.showToast(OrbitL10n.tr("Saved stash"))
            stashMessageInput = ""
            await refreshScopedGitReview(triggerRemote: true)
            if isCurrentGitTarget(scope, cwd: cwd) { await refreshScopedCollabMetadata() }
        }
    }

    private func applyStashScoped(_ entry: GitStashEntry, pop: Bool) async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            if pop {
                _ = try core.gitStashPop(hostId: hid, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
            } else {
                _ = try core.gitStashApply(hostId: hid, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
            }
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.success)
            store.showToast(pop ? OrbitL10n.tr("Popped stash") : OrbitL10n.tr("Applied stash"))
            await refreshScopedGitReview(triggerRemote: true)
            if isCurrentGitTarget(scope, cwd: cwd) { await refreshScopedCollabMetadata() }
        }
    }

    private func dropStashScoped(_ entry: GitStashEntry) async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            _ = try core.gitStashDrop(hostId: hid, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.action)
            await refreshScopedCollabMetadata()
        }
    }

    private func createPrScoped() async {
        let cleanTitle = prTitleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        let cleanBase = prBaseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = prBodyInput
        let draft = prDraft

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            try core.gitCreatePr(
                hostId: hid,
                cwd: cwd,
                title: cleanTitle,
                body: body,
                base: cleanBase.isEmpty ? nil : cleanBase,
                draft: draft
            )
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.success)
            store.showToast(OrbitL10n.tr("PR created"))
            prTitleInput = ""
            prBodyInput = ""
            prDraft = false
            activePanel = nil
            await refreshScopedCollabMetadata()
        }
    }

    private func resolveConflictScoped(file: GitConflictFile, resolution: GitConflictResolution) async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            _ = try core.gitResolveConflict(
                hostId: hid,
                cwd: cwd,
                path: file.path,
                blockIndex: nil,
                resolution: resolution,
                autoStage: true,
                expectedSha256: file.contentSha256
            )
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.success)
            await refreshScopedGitReview(triggerRemote: true)
            if isCurrentGitTarget(scope, cwd: cwd) { await refreshScopedCollabMetadata() }
        }
    }

    private func performRebaseActionScoped(_ action: String) async {
        guard !isMutating, let scope = activeScope, store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        let expectedStep = scopedRebaseStatus?.currentStep

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            switch action {
            case "continue":
                _ = try core.gitRebaseContinue(hostId: hid, cwd: cwd)
            case "skip":
                _ = try core.gitRebaseSkip(hostId: hid, cwd: cwd, expectedStep: expectedStep)
            case "abort":
                _ = try core.gitRebaseAbort(hostId: hid, cwd: cwd)
            default:
                break
            }
        }
        guard isCurrentGitTarget(scope, cwd: cwd) else { return }
        switch outcome {
        case .stale:
            return
        case let .failure(err):
            localError = err
            OrbitHaptics.trigger(.warning)
        case .success:
            OrbitHaptics.trigger(.action)
            await refreshScopedGitReview(triggerRemote: true)
            if isCurrentGitTarget(scope, cwd: cwd) { await refreshScopedCollabMetadata() }
        }
    }
}

// MARK: - Virtualized & Collapsible File Diff Card (Sibling Clickable Actions, Zero Button-in-Button)

private struct DiffFileSectionCard: View {
    @ObservedObject var store: OrbitIosStore
    let file: FfiDiffFile
    let isExpanded: Bool
    let isAutoCollapsedKind: Bool
    let isStagedScope: Bool
    let onToggleExpand: () -> Void
    let onJumpToHunk: (Int) -> Void
    let onOpenInFiles: () -> Void
    let onStageToggle: () -> Void
    var onRequestDiscard: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @State private var showAllLines = false
    @State private var currentHunkCursor = -1

    private let initialLineCap = 120

    private var hunkOffsets: [Int] {
        file.lines.enumerated().compactMap { idx, line in
            line.kind == .hunkHeader ? idx : nil
        }
    }

    private var displayedLines: ArraySlice<FfiDiffLine> {
        if showAllLines || file.lines.count <= initialLineCap {
            return file.lines[...]
        }
        return file.lines.prefix(initialLineCap)
    }

    private var hasCappedRemainingLines: Bool {
        !showAllLines && file.lines.count > initialLineCap
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Strict sibling clickable header + action buttons (zero nested button-in-button)
            HStack(spacing: 0) {
                Button(action: onToggleExpand) {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "chevron.right")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))

                        Text(file.path)
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: OrbitSpacing.xs)

                        if !isExpanded && isAutoCollapsedKind {
                            Text(OrbitL10n.tr("Generated"))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, OrbitSpacing.xs + 2)
                                .padding(.vertical, 1)
                                .background(palette.subtleFill)
                                .clipShape(Capsule())
                        }

                        HStack(spacing: OrbitSpacing.xs) {
                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.added)
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.removed)
                            }
                        }
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.xs)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    OrbitHaptics.trigger(.selection)
                    onOpenInFiles()
                } label: {
                    Image(systemName: "doc.text")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 38, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.fmt("Open %@ in Files", OrbitPathLogic.basename(file.path)))

                Button(action: onStageToggle) {
                    Image(systemName: isStagedScope ? "minus.circle" : "plus.circle")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isStagedScope ? palette.warning : palette.direct)
                        .frame(width: 38, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isStagedScope ? OrbitL10n.tr("Unstage") : OrbitL10n.tr("Stage"))

                if let onRequestDiscard, !isStagedScope {
                    Button(action: onRequestDiscard) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .frame(width: 38, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Discard changes to %@", OrbitPathLogic.basename(file.path)))
                }

                if hunkOffsets.count > 1 {
                    Button {
                        let nextCursor = (currentHunkCursor < 0 || currentHunkCursor + 1 >= hunkOffsets.count)
                            ? 0
                            : (currentHunkCursor + 1)
                        currentHunkCursor = nextCursor
                        let targetOffset = hunkOffsets[nextCursor]
                        if targetOffset >= initialLineCap {
                            showAllLines = true
                        }
                        onJumpToHunk(targetOffset)
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.down")
                                .font(OrbitTypography.iconMicro)
                            Text("\(hunkOffsets.count)")
                                .font(OrbitTypography.meta(.medium))
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.vertical, 3)
                        .background(palette.subtleFill)
                        .clipShape(Capsule())
                        .padding(.trailing, OrbitSpacing.sm)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Jump Next Hunk (%d hunks)", hunkOffsets.count))
                }
            }
            .background(palette.elevated)

            if isExpanded {
                OrbitHairline()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(displayedLines.enumerated()), id: \.offset) { offset, line in
                        diffLineRow(line)
                            .id("diff-hunk-\(file.path)-\(offset)")
                    }

                    if hasCappedRemainingLines {
                        OrbitHairline()
                        Button {
                            OrbitHaptics.trigger(.selection)
                            showAllLines = true
                        } label: {
                            HStack(spacing: OrbitSpacing.xs) {
                                Image(systemName: "arrow.down.to.line")
                                    .font(OrbitTypography.iconMicro)
                                Text(OrbitL10n.fmt("Show all %d lines", file.lines.count))
                                    .font(OrbitTypography.subhead(.medium))
                            }
                            .foregroundStyle(palette.primary)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .background(palette.elevated)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(palette.code)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func diffLineRow(_ line: FfiDiffLine) -> some View {
        let canQuote = (line.kind == .added || line.kind == .removed || line.kind == .context)

        Button {
            guard canQuote else { return }
            store.quoteDiffLine(path: file.path, line: line)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.xs + 2) {
                Text(line.oldLine.map(String.init) ?? "")
                    .font(OrbitTypography.code(.regular).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .frame(minWidth: 36, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)

                Text(line.newLine.map(String.init) ?? "")
                    .font(OrbitTypography.code(.regular).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .frame(minWidth: 36, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)

                Text(linePrefix(line.kind))
                    .font(OrbitTypography.code(.semibold))
                    .foregroundStyle(lineColor(line.kind))
                    .frame(width: 10, alignment: .center)

                Text(line.content)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(lineColor(line.kind))
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if canQuote {
                    Image(systemName: "text.quote")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted.opacity(0.55))
                }
            }
            .padding(.horizontal, OrbitSpacing.sm)
            .padding(.vertical, 3)
            .background(lineBackground(line.kind))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canQuote)
    }

    private func linePrefix(_ kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .meta: return ""
        case .context: return " "
        }
    }

    private func lineColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.primary
        case .meta: return palette.fgMuted
        case .context: return palette.fgPrimary
        }
    }

    private func lineBackground(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added.opacity(0.12)
        case .removed: return palette.removed.opacity(0.12)
        case .hunkHeader: return palette.primary.opacity(0.08)
        case .meta, .context: return Color.clear
        }
    }
}
