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

// MARK: - Lightweight Diff Projection Cache Types

private struct DiffFileDigest: Equatable {
    let path: String
    let additions: UInt32
    let deletions: UInt32
    let lineCount: Int
    let firstLine: String?
    let lastLine: String?

    init(file: FfiDiffFile) {
        self.path = file.path
        self.additions = file.additions
        self.deletions = file.deletions
        self.lineCount = file.lines.count
        self.firstLine = file.lines.first?.content
        self.lastLine = file.lines.last?.content
    }
}

private struct ReviewRevisionKey: Equatable {
    let hostId: String
    let cwd: String
    let revision: UInt64
    let statusRevision: UInt64
    let diffRevision: UInt64
    let cwdIdentityEpoch: UInt64
    let diffFileCount: Int
    let changedFileCount: Int
    let staged: Bool

    init(_ review: FfiGitReview) {
        self.hostId = review.hostId
        self.cwd = review.cwd
        self.revision = review.revision
        self.statusRevision = review.statusRevision
        self.diffRevision = review.diffRevision
        self.cwdIdentityEpoch = review.cwdIdentityEpoch
        self.diffFileCount = review.diffFiles.count
        self.changedFileCount = review.changedFiles.count
        self.staged = review.staged
    }
}

private struct DiffProjectionKey: Equatable {
    let scope: OrbitGitReviewScope
    let targetHostId: String
    let targetCwd: String
    let matchesStoreTarget: Bool
    let localReviewVersion: UInt64
    let unstagedKey: ReviewRevisionKey?
    let stagedKey: ReviewRevisionKey?
    let storeReviewKey: ReviewRevisionKey?
    let storeStagedMode: Bool
    let storeStagedCacheDigest: [DiffFileDigest]
    let storeUnstagedCacheDigest: [DiffFileDigest]
    let trimmedLowerFilter: String
    let fallbackDigest: [DiffFileDigest]
}

private struct CachedDiffProjection {
    var key: DiffProjectionKey? = nil
    var baseDiffFiles: [FfiDiffFile] = []
    var effectiveDiffFiles: [FfiDiffFile] = []
    var filteredDiffFiles: [FfiDiffFile] = []
    var totalChangedCount: Int = 0
    var totalAdditions: Int = 0
    var totalDeletions: Int = 0
    var untrackedPaths: Set<String> = []
    var autoCollapsedByPath: [String: Bool] = [:]
    var hunkOffsetsByPath: [String: [Int]] = [:]
    var gutterDigitsByPath: [String: Int] = [:]
}

/// Isolated observer for `.all` empty-review fallback so `GitDiffWorkspacePanel` never re-renders
/// at 20–40 Hz on streaming assistant token deltas (I21-01).
private struct SessionTurnDiffsFallbackBridge: View {
    @ObservedObject var stageState: OrbitStageStreamState
    let onUpdate: ([FfiDiffFile]) -> Void

    private var digest: [DiffFileDigest] {
        (stageState.agentStage?.sessionTurnDiffs ?? []).map(DiffFileDigest.init(file:))
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                onUpdate(stageState.agentStage?.sessionTurnDiffs ?? [])
            }
            .onChange(of: digest) {
                onUpdate(stageState.agentStage?.sessionTurnDiffs ?? [])
            }
    }
}

// MARK: - Shared Git Review Workspace Panel

private struct GitDiffWorkspacePanel: View {
    @ObservedObject var store: OrbitIosStore
    let isModalSheet: Bool
    let targetHostId: String?
    let targetRootCwd: String?
    let onClose: () -> Void

    @Environment(\.orbitPalette) private var palette

    // Scoped Git Review & Race-Guard State (H-41, H-47)
    @State private var reviewGeneration: UInt64 = 0
    @State private var localReviewVersion: UInt64 = 0
    @State private var activeScope: OrbitHostRequestScope? = nil
    @State private var scopedCwd: String = ""
    @State private var confirmedUnstagedReview: FfiGitReview? = nil
    @State private var confirmedStagedReview: FfiGitReview? = nil
    @State private var fallbackSessionTurnDiffs: [FfiDiffFile] = []
    @State private var cachedProjection = CachedDiffProjection()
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
    @State private var pendingJumpTask: Task<Void, Never>? = nil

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
        self.isModalSheet = isModalSheet
        self.targetHostId = targetHostId
        self.targetRootCwd = targetRootCwd
        self.onClose = onClose
    }

    private var targetHost: FfiHostCard? {
        guard !currentTargetHostId.isEmpty else { return nil }
        return store.hosts.first(where: { $0.hostId == currentTargetHostId })
    }

    private var compactTargetHostLabel: String? {
        guard store.hosts.count > 1, !currentTargetHostId.isEmpty else { return nil }
        if let host = targetHost {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: currentTargetHostId, displayName: "", in: store.hosts)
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

    private var trimmedFilterQuery: String {
        store.diffFileFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeProjectionKey() -> DiffProjectionKey {
        let usesStoreFallback = confirmedUnstagedReview == nil && confirmedStagedReview == nil
        let matchedStore = usesStoreFallback ? matchedStoreGitReview : nil
        let storeCacheKey = matchedStore.map { "\($0.hostId)::\(OrbitPathLogic.normalizePath($0.cwd))" }
        let stagedCacheDigest: [DiffFileDigest] = {
            guard usesStoreFallback, let matchedStore else { return [] }
            let direct = storeCacheKey.flatMap { store.gitStagedDiffCache[$0] }
                ?? store.gitStagedDiffCache["\(matchedStore.hostId)::\(matchedStore.cwd)"]
                ?? []
            return direct.map(DiffFileDigest.init(file:))
        }()
        let unstagedCacheDigest: [DiffFileDigest] = {
            guard usesStoreFallback, let matchedStore else { return [] }
            let direct = storeCacheKey.flatMap { store.gitUnstagedDiffCache[$0] }
                ?? store.gitUnstagedDiffCache["\(matchedStore.hostId)::\(matchedStore.cwd)"]
                ?? []
            return direct.map(DiffFileDigest.init(file:))
        }()
        let fallbackDigest: [DiffFileDigest] = store.gitReviewScope == .all && matchesStoreTarget
            ? fallbackSessionTurnDiffs.map(DiffFileDigest.init(file:))
            : []
        return DiffProjectionKey(
            scope: store.gitReviewScope,
            targetHostId: currentTargetHostId,
            targetCwd: currentTargetCwd,
            matchesStoreTarget: matchesStoreTarget,
            localReviewVersion: localReviewVersion,
            unstagedKey: confirmedUnstagedReview.map(ReviewRevisionKey.init),
            stagedKey: confirmedStagedReview.map(ReviewRevisionKey.init),
            storeReviewKey: matchedStore.map(ReviewRevisionKey.init),
            storeStagedMode: usesStoreFallback ? store.gitStagedMode : false,
            storeStagedCacheDigest: stagedCacheDigest,
            storeUnstagedCacheDigest: unstagedCacheDigest,
            trimmedLowerFilter: trimmedFilterQuery.lowercased(),
            fallbackDigest: fallbackDigest
        )
    }

    private func buildDiffProjection(for key: DiffProjectionKey) -> CachedDiffProjection {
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

        let baseFiles: [FfiDiffFile]
        if unstaged == nil && staged == nil {
            if matchedStoreGitReview != nil {
                baseFiles = store.effectiveGitDiffFiles(for: key.scope)
            } else {
                baseFiles = []
            }
        } else {
            switch key.scope {
            case .staged:
                let base = staged?.diffFiles ?? []
                var seen = Set(base.map(\.path))
                var merged = base
                for entry in (staged?.changedFiles ?? unstaged?.changedFiles ?? []) where entry.staged && !seen.contains(entry.path) {
                    seen.insert(entry.path)
                    merged.append(syntheticEntry(for: entry))
                }
                baseFiles = merged

            case .workingTree:
                let base = unstaged?.diffFiles ?? []
                var seen = Set(base.map(\.path))
                var merged = base
                for entry in (unstaged?.changedFiles ?? staged?.changedFiles ?? []) where (!entry.staged || entry.untracked) && !seen.contains(entry.path) {
                    seen.insert(entry.path)
                    merged.append(syntheticEntry(for: entry))
                }
                baseFiles = merged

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
                baseFiles = orderedPaths.compactMap { mergedByPath[$0] }
            }
        }

        let effectiveFiles: [FfiDiffFile]
        if key.scope == .all && baseFiles.isEmpty && key.matchesStoreTarget {
            if !fallbackSessionTurnDiffs.isEmpty {
                effectiveFiles = fallbackSessionTurnDiffs
            } else if let sessionDiffs = store.agentStage?.sessionTurnDiffs, !sessionDiffs.isEmpty {
                effectiveFiles = sessionDiffs
            } else {
                effectiveFiles = []
            }
        } else {
            effectiveFiles = baseFiles
        }

        let filteredFiles: [FfiDiffFile]
        if key.trimmedLowerFilter.isEmpty {
            filteredFiles = effectiveFiles
        } else {
            let q = key.trimmedLowerFilter
            filteredFiles = effectiveFiles.filter { file in
                file.path.lowercased().contains(q)
                    || OrbitPathLogic.basename(file.path).lowercased().contains(q)
            }
        }

        var totalAdds = 0
        var totalDels = 0
        var autoCollapsed: [String: Bool] = [:]
        var hunkOffsets: [String: [Int]] = [:]
        var gutterDigits: [String: Int] = [:]
        autoCollapsed.reserveCapacity(effectiveFiles.count)
        hunkOffsets.reserveCapacity(effectiveFiles.count)
        gutterDigits.reserveCapacity(effectiveFiles.count)

        for file in effectiveFiles {
            totalAdds += Int(file.additions)
            totalDels += Int(file.deletions)
            autoCollapsed[file.path] = GitDiffHeuristics.shouldAutoCollapse(path: file.path)

            var offsets: [Int] = []
            var maxLineNo: UInt32 = 0
            for (idx, line) in file.lines.enumerated() {
                if line.kind == .hunkHeader {
                    offsets.append(idx)
                }
                if let oldLine = line.oldLine, oldLine > maxLineNo {
                    maxLineNo = oldLine
                }
                if let newLine = line.newLine, newLine > maxLineNo {
                    maxLineNo = newLine
                }
            }
            hunkOffsets[file.path] = offsets
            gutterDigits[file.path] = max(2, String(max(1, maxLineNo)).count)
        }

        var untracked: Set<String> = []
        for entry in (activeReview?.changedFiles ?? []) where entry.untracked || entry.status.contains("?") {
            untracked.insert(entry.path)
        }

        return CachedDiffProjection(
            key: key,
            baseDiffFiles: baseFiles,
            effectiveDiffFiles: effectiveFiles,
            filteredDiffFiles: filteredFiles,
            totalChangedCount: max(effectiveFiles.count, activeReview?.changedFiles.count ?? 0),
            totalAdditions: totalAdds,
            totalDeletions: totalDels,
            untrackedPaths: untracked,
            autoCollapsedByPath: autoCollapsed,
            hunkOffsetsByPath: hunkOffsets,
            gutterDigitsByPath: gutterDigits
        )
    }

    private func syncProjectionIfNeeded() {
        let key = makeProjectionKey()
        guard cachedProjection.key != key else { return }
        cachedProjection = buildDiffProjection(for: key)
    }

    private var displayedError: String? {
        if let err = localError, !err.isEmpty { return err }
        if matchesStoreTarget, let err = store.gitWriteError, !err.isEmpty { return err }
        return nil
    }

    private func isFileExpanded(_ path: String, projection: CachedDiffProjection) -> Bool {
        if let explicit = expandedOverrides[path] {
            return explicit
        }
        let autoCollapsed = projection.autoCollapsedByPath[path] ?? GitDiffHeuristics.shouldAutoCollapse(path: path)
        return !autoCollapsed
    }

    private func toggleAllFilteredFiles(projection: CachedDiffProjection, anyExpanded: Bool) {
        OrbitHaptics.trigger(.selection)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
            if anyExpanded {
                for file in projection.filteredDiffFiles {
                    expandedOverrides[file.path] = false
                }
            } else {
                let hasNonGenerated = projection.filteredDiffFiles.contains { file in
                    !(projection.autoCollapsedByPath[file.path] ?? GitDiffHeuristics.shouldAutoCollapse(path: file.path))
                }
                for file in projection.filteredDiffFiles {
                    let autoCollapsed = projection.autoCollapsedByPath[file.path]
                        ?? GitDiffHeuristics.shouldAutoCollapse(path: file.path)
                    expandedOverrides[file.path] = hasNonGenerated ? !autoCollapsed : true
                }
            }
        }
    }

    var body: some View {
        let projectionKey = makeProjectionKey()
        let projection = cachedProjection.key == projectionKey
            ? cachedProjection
            : buildDiffProjection(for: projectionKey)
        let anyFilteredExpanded = projection.filteredDiffFiles.contains {
            isFileExpanded($0.path, projection: projection)
        }
        let needsSessionFallbackObserver = store.gitReviewScope == .all
            && matchesStoreTarget
            && projection.baseDiffFiles.isEmpty

        VStack(spacing: 0) {
            headerBar
            branchAndStagedControls(projection: projection, anyFilteredExpanded: anyFilteredExpanded)
            gitWriteActionsBar(totalChangedCount: projection.totalChangedCount)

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

            if diffUnverified && !projection.effectiveDiffFiles.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(diffVerificationError ?? OrbitL10n.tr("Diff could not be verified"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.warning)
                        .lineLimit(2)
                    Spacer(minLength: OrbitSpacing.xs)
                    Button {
                        OrbitHaptics.trigger(.selection)
                        Task { await refreshScopedGitReview(triggerRemote: true) }
                    } label: {
                        Text(OrbitL10n.tr("Retry"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.sm)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, 2)
                .background(palette.warning.opacity(palette.isDark ? 0.12 : 0.08))
            }

            OrbitHairline()
            diffScrollBody(projection: projection)
        }
        .background {
            if needsSessionFallbackObserver {
                SessionTurnDiffsFallbackBridge(stageState: store.stageState) { diffs in
                    guard fallbackSessionTurnDiffs != diffs else { return }
                    fallbackSessionTurnDiffs = diffs
                    localReviewVersion &+= 1
                }
            }
        }
        .onAppear {
            syncProjectionIfNeeded()
            resetScopedReview()
        }
        .onDisappear {
            collabMetadataGeneration &+= 1
            reviewGeneration &+= 1
            activeScope = nil
            refreshTask?.cancel()
            refreshTask = nil
            pendingJumpTask?.cancel()
            pendingJumpTask = nil
        }
        .onChange(of: projectionKey) {
            syncProjectionIfNeeded()
        }
        .onChange(of: store.hostSelectionEpoch) { resetScopedReview() }
        .onChange(of: targetHostId) { resetScopedReview() }
        .onChange(of: requestedCwd) { _, newCwd in
            guard newCwd != scopedCwd else { return }
            resetScopedReview()
        }
        .onChange(of: store.gitReviewScope) {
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
                    Task { await checkoutBranchScoped(branch: sanitized, create: true) }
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
                    inlineActionPanel(panel, totalChangedCount: projection.totalChangedCount)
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
        HStack(spacing: OrbitSpacing.xs) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Git Review"))
                        .font(OrbitTypography.title)
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if isReverifyingDiff || isMutating {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 13)
                    }
                }

                if let hostLabel = compactTargetHostLabel {
                    HStack(spacing: 5) {
                        if let state = targetHost?.connectionState {
                            Circle()
                                .fill(palette.connectionColor(state))
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(hostLabel)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            Spacer(minLength: OrbitSpacing.xs)

            Button {
                OrbitHaptics.trigger(.selection)
                refreshTask?.cancel()
                refreshTask = Task {
                    await refreshScopedGitReview(triggerRemote: true)
                    guard !Task.isCancelled else { return }
                    await refreshScopedCollabMetadata()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 32, height: 32)
                    .background(palette.subtleFill, in: Circle())
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .disabled(isLoadingDiff || isReverifyingDiff || isMutating)
            .opacity((isLoadingDiff || isReverifyingDiff || isMutating) ? 0.45 : 1.0)
            .accessibilityLabel(OrbitL10n.tr("Refresh"))

            if isModalSheet {
                Button(action: onClose) {
                    Text(OrbitL10n.tr("Done"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .orbitGlassSurface(
                            in: Capsule(),
                            interactive: true,
                            fallbackFill: palette.elevated,
                            fallbackBorder: palette.hairline,
                            fallbackShadowOpacity: palette.isDark ? 0.16 : 0.05
                        )
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Close Git Review"))
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.top, isModalSheet ? OrbitSpacing.md : OrbitSpacing.xs)
        .padding(.bottom, OrbitSpacing.xs)
        .frame(minHeight: 50)
    }

    // MARK: - Branch + Ahead/Behind + Scope Switcher + Filter

    private func branchAndStagedControls(
        projection: CachedDiffProjection,
        anyFilteredExpanded: Bool
    ) -> some View {
        let branchName = activeReview?.branch ?? (matchesStoreTarget ? store.activeGitBranch : nil) ?? "HEAD"
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                HStack(spacing: OrbitSpacing.xs) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.primary)
                        .accessibilityHidden(true)

                    Text(branchName)
                        .font(OrbitTypography.code(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, OrbitSpacing.sm + 2)
                .padding(.vertical, 4)
                .background(palette.subtleFill)
                .clipShape(Capsule())
                .accessibilityElement(children: .combine)

                if let ahead = activeReview?.ahead, let behind = activeReview?.behind, (ahead > 0 || behind > 0) {
                    HStack(spacing: OrbitSpacing.xs) {
                        if ahead > 0 {
                            Text("↑\(ahead)")
                                .font(OrbitTypography.meta(.medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.added)
                        }
                        if behind > 0 {
                            Text("↓\(behind)")
                                .font(OrbitTypography.meta(.medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.warning)
                        }
                    }
                    .layoutPriority(1)
                }

                Spacer(minLength: OrbitSpacing.xs)

                HStack(spacing: OrbitSpacing.xs + 2) {
                    if projection.totalAdditions > 0 || projection.totalDeletions > 0 {
                        HStack(spacing: 3) {
                            if projection.totalAdditions > 0 {
                                Text("+\(projection.totalAdditions)")
                                    .font(OrbitTypography.meta(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(diffStatInk(added: true))
                            }
                            if projection.totalDeletions > 0 {
                                Text("-\(projection.totalDeletions)")
                                    .font(OrbitTypography.meta(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(diffStatInk(added: false))
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            OrbitL10n.fmt("%d additions, %d deletions", projection.totalAdditions, projection.totalDeletions)
                        )
                    }

                    Text(OrbitL10n.fmt("%d files", projection.effectiveDiffFiles.count))
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                .layoutPriority(1)
            }

            // Segmented Unstaged / Staged / All Changes Toggle
            HStack(spacing: OrbitSpacing.xs) {
                ForEach(OrbitGitReviewScope.allCases) { scope in
                    stagedSegmentButton(title: OrbitL10n.tr(scope.label), isSelected: store.gitReviewScope == scope) {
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

            // File Filter + Collapse/Expand Toggle (36pt visual pill inside unclipped 44pt tap height)
            if !projection.effectiveDiffFiles.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    HStack(spacing: 0) {
                        Image(systemName: "magnifyingglass")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.fgMuted)
                            .padding(.leading, OrbitSpacing.md)
                            .padding(.trailing, OrbitSpacing.sm)
                            .accessibilityHidden(true)

                        TextField(OrbitL10n.tr("Filter modified files…"), text: $store.diffFileFilterQuery)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .padding(.trailing, store.diffFileFilterQuery.isEmpty ? OrbitSpacing.md : 0)

                        if !store.diffFileFilterQuery.isEmpty {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                store.diffFileFilterQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(OrbitTypography.iconSmall)
                                    .foregroundStyle(palette.fgMuted)
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Clear Diff File Filter"))
                        }
                    }
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.subtleFill)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                            .padding(.vertical, 4)
                    }

                    Button {
                        toggleAllFilteredFiles(projection: projection, anyExpanded: anyFilteredExpanded)
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            Image(
                                systemName: anyFilteredExpanded
                                    ? "rectangle.compress.vertical"
                                    : "rectangle.expand.vertical"
                            )
                            .font(OrbitTypography.iconMicro)
                            .accessibilityHidden(true)
                            Text(anyFilteredExpanded ? OrbitL10n.tr("Collapse") : OrbitL10n.tr("Expand"))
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
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel(anyFilteredExpanded ? OrbitL10n.tr("Collapse") : OrbitL10n.tr("Expand"))
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.bottom, OrbitSpacing.xs)
    }

    private func diffStatInk(added: Bool) -> Color {
        if palette.isDark {
            return added ? palette.added : palette.removed
        }
        return added ? Color(hex: "#0B5D40") : Color(hex: "#9E1F2E")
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
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? palette.elevated : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Git Write Actions Strip (Stage/Unstage, Commit, Push, Stash, PR, Branch)

    private func gitWriteActionsBar(totalChangedCount: Int) -> some View {
        let stashes = scopedStashes
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if store.gitReviewScope == .staged {
                    gitActionChip(OrbitL10n.tr("Unstage All"), icon: "minus.circle", active: false) {
                        Task { await stageOrUnstageScoped(paths: [], all: true, unstage: true) }
                    }
                    .disabled(totalChangedCount == 0)
                    .opacity(totalChangedCount == 0 ? 0.45 : 1.0)
                } else {
                    gitActionChip(OrbitL10n.tr("Stage All"), icon: "plus.circle", active: false) {
                        Task { await stageOrUnstageScoped(paths: [], all: true, unstage: false) }
                    }
                    .disabled(totalChangedCount == 0)
                    .opacity(totalChangedCount == 0 ? 0.45 : 1.0)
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
                        Task { await checkoutBranchScoped(branch: "main", create: false) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .semibold))
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Branch"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 34)
                    .background(palette.subtleFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.bottom, OrbitSpacing.xs)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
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
                    .accessibilityHidden(true)
                Text(title)
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(active ? palette.onPrimary : palette.fgPrimary)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(active ? palette.primary : palette.subtleFill, in: Capsule())
            .overlay(
                Capsule().strokeBorder(active ? Color.clear : palette.hairline, lineWidth: 0.5)
            )
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: - Inline Action Panels (Push, Typed-Filename Discard, Commit, Stash, PR)

    @ViewBuilder
    private func inlineActionPanel(_ panel: ActiveInlinePanel, totalChangedCount: Int) -> some View {
        switch panel {
        case .push:
            pushInlineCard
        case let .discard(path):
            discardConfirmationCard(targetPath: path)
        case .commit:
            commitInlineCard
        case .stash:
            stashInlineCard(totalChangedCount: totalChangedCount)
        case .pr:
            prInlineCard
        }
    }

    private func panelCloseButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 30, height: 30)
                .background(palette.subtleFill, in: Circle())
                .orbitHitTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.tr("Close"))
    }

    private var pushInlineCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Push Commits"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                panelCloseButton { activePanel = nil }
            }

            HStack(spacing: OrbitSpacing.sm) {
                TextField(OrbitL10n.tr("Remote (origin)"), text: $pushRemoteInput)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .frame(minHeight: 40)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                TextField(OrbitL10n.tr("Branch (current)"), text: $pushBranchInput)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .frame(minHeight: 40)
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
                    .frame(height: 36)
                    .background(palette.primary, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isMutating)
                .opacity(isMutating ? 0.45 : 1.0)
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
        let canDiscard = matchesExact && !isMutating

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.danger)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Discard Local Changes"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                Spacer()
                panelCloseButton {
                    activePanel = nil
                    discardConfirmInput = ""
                    discardIncludeUntracked = false
                }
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
                .frame(minHeight: 40)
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
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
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
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.danger, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canDiscard)
                .opacity(canDiscard ? 1.0 : 0.45)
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
        let isCommitDisabled = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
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
                                .accessibilityHidden(true)
                        }
                        Text(OrbitL10n.tr("Generate"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(palette.subtleFill, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isGeneratingCommitMsg || isMutating)
                .opacity((isGeneratingCommitMsg || isMutating) ? 0.45 : 1.0)

                panelCloseButton { activePanel = nil }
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
                        .frame(height: 36)
                        .background(palette.primary, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCommitDisabled)
                .opacity(isCommitDisabled ? 0.42 : 1.0)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    private func stashInlineCard(totalChangedCount: Int) -> some View {
        let stashes = scopedStashes
        let isSaveDisabled = totalChangedCount == 0 || isMutating
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Stash"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                panelCloseButton { activePanel = nil }
            }

            HStack(spacing: OrbitSpacing.sm) {
                TextField(OrbitL10n.tr("Optional stash message"), text: $stashMessageInput)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 40)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button {
                    Task { await saveStashScoped() }
                } label: {
                    Text(OrbitL10n.tr("Save"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.primary, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSaveDisabled)
                .opacity(isSaveDisabled ? 0.42 : 1.0)
            }

            Toggle(OrbitL10n.tr("Include untracked files"), isOn: $stashIncludeUntracked)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .tint(palette.direct)

            if !stashes.isEmpty {
                OrbitHairline()
                VStack(spacing: 0) {
                    ForEach(Array(stashes.prefix(8).enumerated()), id: \.element.stashRef) { idx, entry in
                        if idx > 0 {
                            OrbitHairline()
                        }
                        HStack(spacing: OrbitSpacing.xs) {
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
                            Spacer(minLength: OrbitSpacing.xs)

                            Button {
                                Task { await applyStashScoped(entry, pop: true) }
                            } label: {
                                Text(OrbitL10n.tr("Pop"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.sm + 2)
                                    .frame(height: 32)
                                    .background(palette.subtleFill, in: Capsule())
                                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isMutating)

                            Menu {
                                Button {
                                    Task { await applyStashScoped(entry, pop: false) }
                                } label: {
                                    Label(OrbitL10n.tr("Apply"), systemImage: "arrow.down.doc")
                                }
                                Section {
                                    Button(role: .destructive) {
                                        dropConfirmEntry = entry
                                    } label: {
                                        Label(OrbitL10n.tr("Drop Stash"), systemImage: "trash")
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .orbitHitTarget()
                            }
                            .disabled(isMutating)
                            .accessibilityLabel(OrbitL10n.tr("More actions"))
                        }
                        .padding(.vertical, 4)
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
        let isCreateDisabled = prTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Create Pull Request"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                panelCloseButton { activePanel = nil }
            }

            TextField(OrbitL10n.tr("PR title"), text: $prTitleInput)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, 10)
                .frame(minHeight: 40)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            TextField(OrbitL10n.tr("Base branch (e.g. main)"), text: $prBaseBranch)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .frame(minHeight: 40)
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
                        .frame(height: 36)
                        .background(palette.primary, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCreateDisabled)
                .opacity(isCreateDisabled ? 0.42 : 1.0)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    // MARK: - Status Banners

    private func errorBanner(_ err: String) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.danger)
                .accessibilityHidden(true)
            Text(err)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.danger)
                .lineLimit(2)
            Spacer(minLength: OrbitSpacing.xs)
            Button {
                localError = nil
                if matchesStoreTarget {
                    store.gitWriteError = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Dismiss"))
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.xs)
        .padding(.vertical, 2)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
    }

    private func openPrStatusBanner(_ pr: GitPrStatus, number: UInt64) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: "arrow.triangle.pull")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.direct)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.fmt("PR #%@ · %@", String(number), pr.title ?? ""))
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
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
                        Text(decision).foregroundStyle(palette.fgMuted).lineLimit(1)
                    }
                }
                .font(OrbitTypography.meta(.medium))
                .monospacedDigit()
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 4)

            if let urlStr = pr.url, let url = URL(string: urlStr) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    OrbitExternalLinkRouter.open(url)
                } label: {
                    Text(OrbitL10n.tr("Open"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, OrbitSpacing.sm)
                        .frame(height: 32)
                        .background(palette.subtleFill, in: Capsule())
                        .orbitHitTarget()
                }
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
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.sm)
        .padding(.vertical, 4)
        .background(palette.recessed)
    }

    private func rebaseProgressBanner(_ rebase: GitRebaseStatus) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.warning)
                .accessibilityHidden(true)
            Text(OrbitL10n.tr("Rebase in Progress"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
            Spacer(minLength: OrbitSpacing.xs)

            Button {
                Task { await performRebaseActionScoped("continue") }
            } label: {
                Text(OrbitL10n.tr("Continue"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.direct)
                    .padding(.horizontal, OrbitSpacing.sm + 2)
                    .frame(height: 32)
                    .background(palette.elevated, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .disabled(isMutating)

            Menu {
                Button {
                    Task { await performRebaseActionScoped("skip") }
                } label: {
                    Label(OrbitL10n.tr("Skip"), systemImage: "forward.end")
                }
                Section {
                    Button(role: .destructive) {
                        Task { await performRebaseActionScoped("abort") }
                    } label: {
                        Label(OrbitL10n.tr("Abort"), systemImage: "xmark.octagon")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .orbitHitTarget()
            }
            .disabled(isMutating)
            .accessibilityLabel(OrbitL10n.tr("More actions"))
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.xs)
        .padding(.vertical, 4)
        .background(palette.warning.opacity(palette.isDark ? 0.14 : 0.10))
    }

    private var conflictsBanner: some View {
        let conflicts = scopedConflicts
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(OrbitL10n.tr("Merge Conflicts")) (\(conflicts.count))")
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.danger)
                .padding(.top, 4)
            ForEach(conflicts.prefix(4), id: \.path) { file in
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitPathLogic.basename(file.path))
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: OrbitSpacing.xs)

                    Menu {
                        Button(OrbitL10n.tr("Keep Ours")) {
                            Task { await resolveConflictScoped(file: file, resolution: .ours) }
                        }
                        Button(OrbitL10n.tr("Keep Theirs")) {
                            Task { await resolveConflictScoped(file: file, resolution: .theirs) }
                        }
                        Button(OrbitL10n.tr("Keep Both")) {
                            Task { await resolveConflictScoped(file: file, resolution: .both) }
                        }
                    } label: {
                        Text(OrbitL10n.tr("Resolve"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, OrbitSpacing.sm + 2)
                            .frame(height: 32)
                            .background(palette.elevated, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                            .orbitHitTarget()
                    }
                    .disabled(isMutating)
                    .accessibilityLabel(OrbitL10n.fmt("Resolve %@", OrbitPathLogic.basename(file.path)))
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 4)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
    }

    // MARK: - Virtualized Diff Stream

    private func diffScrollBody(projection: CachedDiffProjection) -> some View {
        let effectiveFiles = projection.effectiveDiffFiles
        let filteredFiles = projection.filteredDiffFiles

        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !filteredFiles.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: OrbitSpacing.xs) {
                            ForEach(filteredFiles, id: \.path) { file in
                                let base = OrbitPathLogic.basename(file.path)
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    let wasCollapsed = !isFileExpanded(file.path, projection: projection)
                                    expandedOverrides[file.path] = true
                                    scheduleScroll(
                                        proxy: proxy,
                                        targetId: "diff-file-\(file.path)",
                                        anchor: .top,
                                        needsLayoutDelay: wasCollapsed
                                    )
                                } label: {
                                    HStack(spacing: OrbitSpacing.xs) {
                                        Text(base)
                                            .font(OrbitTypography.code(.medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)

                                        if file.additions > 0 {
                                            Text("+\(file.additions)")
                                                .font(OrbitTypography.meta(.medium))
                                                .monospacedDigit()
                                                .foregroundStyle(diffStatInk(added: true))
                                        }
                                        if file.deletions > 0 {
                                            Text("-\(file.deletions)")
                                                .font(OrbitTypography.meta(.medium))
                                                .monospacedDigit()
                                                .foregroundStyle(diffStatInk(added: false))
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
                                .accessibilityLabel(
                                    "\(base), \(OrbitL10n.fmt("%d additions, %d deletions", Int(file.additions), Int(file.deletions)))"
                                )
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.xs)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    OrbitHairline()
                }

                if isLoadingDiff && effectiveFiles.isEmpty {
                    VStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                        Text(OrbitL10n.tr("Loading diff…"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if effectiveFiles.isEmpty {
                    if diffUnverified || !hasConfirmedDiff {
                        unverifiedDiffState
                    } else {
                        cleanTreeZeroState
                    }
                } else if filteredFiles.isEmpty {
                    filteredZeroState
                } else {
                    GeometryReader { geo in
                        let cardAvailableWidth = max(1, geo.size.width - OrbitSpacing.lg * 2)
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(alignment: .leading, spacing: OrbitSpacing.md) {
                                ForEach(filteredFiles, id: \.path) { file in
                                    let isExpanded = isFileExpanded(file.path, projection: projection)
                                    let isAutoCollapsed = projection.autoCollapsedByPath[file.path]
                                        ?? GitDiffHeuristics.shouldAutoCollapse(path: file.path)
                                    let offsets = projection.hunkOffsetsByPath[file.path] ?? []
                                    let digits = projection.gutterDigitsByPath[file.path] ?? 2

                                    DiffFileSectionCard(
                                        file: file,
                                        hunkOffsets: offsets,
                                        gutterDigits: digits,
                                        availableWidth: cardAvailableWidth,
                                        isExpanded: isExpanded,
                                        isAutoCollapsedKind: isAutoCollapsed,
                                        isStagedScope: store.gitReviewScope == .staged,
                                        onToggleExpand: {
                                            OrbitHaptics.trigger(.selection)
                                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                                                expandedOverrides[file.path] = !isExpanded
                                            }
                                        },
                                        onJumpToHunk: { hunkOffset, didExpandCap in
                                            OrbitHaptics.trigger(.selection)
                                            let wasCollapsed = !isExpanded
                                            expandedOverrides[file.path] = true
                                            scheduleScroll(
                                                proxy: proxy,
                                                targetId: "diff-hunk-\(file.path)-\(hunkOffset)",
                                                anchor: .topLeading,
                                                needsLayoutDelay: wasCollapsed || didExpandCap
                                            )
                                        },
                                        onOpenInFiles: {
                                            store.openWorkspaceFiles(
                                                initialPath: file.path,
                                                hostId: currentTargetHostId,
                                                rootCwd: currentTargetCwd
                                            )
                                        },
                                        onCopyPath: {
                                            UIPasteboard.general.string = file.path
                                            OrbitHaptics.trigger(.selection)
                                            store.showToast(OrbitL10n.tr("Path copied"))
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
                                        onQuoteLine: { line in
                                            store.quoteDiffLine(path: file.path, line: line)
                                        },
                                        onRequestDiscard: store.gitReviewScope != .staged ? {
                                            OrbitHaptics.trigger(.warning)
                                            discardConfirmInput = ""
                                            discardIncludeUntracked = projection.untrackedPaths.contains(file.path)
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
                        .scrollDismissesKeyboard(.interactively)
                        .refreshable {
                            OrbitHaptics.trigger(.selection)
                            await refreshScopedGitReview(triggerRemote: true)
                            await refreshScopedCollabMetadata()
                        }
                        .onAppear {
                            jumpToRequestedDiffFileIfNeeded(proxy: proxy)
                        }
                        .onChange(of: store.jumpToDiffFilePath) {
                            jumpToRequestedDiffFileIfNeeded(proxy: proxy)
                        }
                    }
                }
            }
        }
    }

    private func scheduleScroll(
        proxy: ScrollViewProxy,
        targetId: String,
        anchor: UnitPoint,
        needsLayoutDelay: Bool
    ) {
        pendingJumpTask?.cancel()
        if !needsLayoutDelay {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                proxy.scrollTo(targetId, anchor: anchor)
            }
            return
        }
        pendingJumpTask = Task { @MainActor in
            await Task.yield()
            do { try await Task.sleep(nanoseconds: 65_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                proxy.scrollTo(targetId, anchor: anchor)
            }
        }
    }

    private func jumpToRequestedDiffFileIfNeeded(proxy: ScrollViewProxy) {
        guard let jump = store.jumpToDiffFilePath else { return }
        expandedOverrides[jump] = true
        pendingJumpTask?.cancel()
        pendingJumpTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
            guard !Task.isCancelled else { return }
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
                .accessibilityHidden(true)
            Text(OrbitL10n.tr("Diff could not be verified"))
                .font(OrbitTypography.body(.medium))
                .foregroundStyle(palette.fgPrimary)
            Text(diffVerificationError ?? OrbitL10n.tr("Tap Retry to refresh git status from the host."))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, OrbitSpacing.xl)
            Button {
                OrbitHaptics.trigger(.selection)
                Task { await refreshScopedGitReview(triggerRemote: true) }
            } label: {
                Text(OrbitL10n.tr("Retry"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .frame(height: 38)
                    .background(palette.primary, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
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
                .accessibilityHidden(true)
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
                    .orbitHitTarget()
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
                        .accessibilityHidden(true)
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
            .scrollDismissesKeyboard(.interactively)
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

    private func checkoutBranchScoped(branch: String, create: Bool) async {
        let cleanBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBranch.isEmpty,
              !isMutating,
              let scope = activeScope ?? captureTargetScope(),
              store.isScopeCurrent(scope) else { return }
        let cwd = currentTargetCwd
        guard !cwd.isEmpty else { return }

        collabMetadataGeneration &+= 1
        isMutating = true
        localError = nil
        defer { isMutating = false }

        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            _ = try core.desktopBridge().gitCheckoutBranchJson(
                hostId: hid,
                cwd: cwd,
                branch: cleanBranch,
                create: create,
                startPoint: nil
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
            store.showToast(OrbitL10n.fmt("Switched to %@", cleanBranch))
            if matchesStoreTarget {
                store.refreshGitReview()
                store.refreshGitWriteMetadata()
            }
            await refreshScopedGitReview(triggerRemote: true)
            if isCurrentGitTarget(scope, cwd: cwd) {
                await refreshScopedCollabMetadata()
            }
        }
    }

    private func resetScopedReview() {
        refreshTask?.cancel()
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        reviewGeneration &+= 1
        collabMetadataGeneration &+= 1
        activeScope = captureTargetScope()
        scopedCwd = requestedCwd
        confirmedUnstagedReview = nil
        confirmedStagedReview = nil
        fallbackSessionTurnDiffs = matchesStoreTarget ? (store.agentStage?.sessionTurnDiffs ?? []) : []
        localReviewVersion &+= 1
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
        localReviewVersion &+= 1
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

// MARK: - Virtualized & Collapsible File Diff Card (Sibling Clickable Actions, Zero Store Subscription)

private struct DiffFileSectionCard: View {
    let file: FfiDiffFile
    let hunkOffsets: [Int]
    let gutterDigits: Int
    let availableWidth: CGFloat
    let isExpanded: Bool
    let isAutoCollapsedKind: Bool
    let isStagedScope: Bool
    let onToggleExpand: () -> Void
    let onJumpToHunk: (_ hunkOffset: Int, _ didExpandCap: Bool) -> Void
    let onOpenInFiles: () -> Void
    let onCopyPath: () -> Void
    let onStageToggle: () -> Void
    let onQuoteLine: (FfiDiffLine) -> Void
    var onRequestDiscard: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showAllLines = false
    @State private var currentHunkCursor = -1
    @State private var virtualJumpRow: Int? = nil
    @State private var virtualJumpNonce: UInt64 = 0

    private let initialLineCap = 120

    private var displayedLines: ArraySlice<FfiDiffLine> {
        if showAllLines || file.lines.count <= initialLineCap {
            return file.lines[...]
        }
        return file.lines.prefix(initialLineCap)
    }

    private var hasCappedRemainingLines: Bool {
        !showAllLines && file.lines.count > initialLineCap
    }

    private var gutterColumnWidth: CGFloat {
        let cellW = OrbitTypography.terminalCellMetrics().width
        return ceil(CGFloat(max(2, gutterDigits)) * cellW) + 2
    }

    private var basename: String {
        OrbitPathLogic.basename(file.path)
    }

    var body: some View {
        let statAddedColor = palette.isDark ? palette.added : Color(hex: "#0B5D40")
        let statRemovedColor = palette.isDark ? palette.removed : Color(hex: "#9E1F2E")
        let gutterW = gutterColumnWidth

        VStack(alignment: .leading, spacing: 0) {
            // Strict sibling clickable header + Stage/Unstage + restrained overflow Menu (zero button-in-button)
            HStack(spacing: 0) {
                Button(action: onToggleExpand) {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "chevron.right")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .accessibilityHidden(true)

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
                                .layoutPriority(1)
                        }

                        if file.additions > 0 || file.deletions > 0 {
                            HStack(spacing: OrbitSpacing.xs) {
                                if file.additions > 0 {
                                    Text("+\(file.additions)")
                                        .font(OrbitTypography.meta(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(statAddedColor)
                                }
                                if file.deletions > 0 {
                                    Text("-\(file.deletions)")
                                        .font(OrbitTypography.meta(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(statRemovedColor)
                                }
                            }
                            .layoutPriority(1)
                        }
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.xs)
                    .padding(.vertical, 6)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    "\(file.path), \(OrbitL10n.fmt("%d additions, %d deletions", Int(file.additions), Int(file.deletions)))"
                )
                .accessibilityHint(isExpanded ? OrbitL10n.tr("Collapse") : OrbitL10n.tr("Expand"))

                Button(action: onStageToggle) {
                    Image(systemName: isStagedScope ? "minus.circle" : "plus.circle")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(isStagedScope ? palette.warning : palette.direct)
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    isStagedScope
                        ? "\(OrbitL10n.tr("Unstage")) \(basename)"
                        : "\(OrbitL10n.tr("Stage")) \(basename)"
                )

                Menu {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        onOpenInFiles()
                    } label: {
                        Label(OrbitL10n.tr("Open in Files"), systemImage: "doc.text")
                    }

                    if hunkOffsets.count > 1 {
                        Button {
                            let nextCursor = (currentHunkCursor < 0 || currentHunkCursor + 1 >= hunkOffsets.count)
                                ? 0
                                : (currentHunkCursor + 1)
                            currentHunkCursor = nextCursor
                            let targetOffset = hunkOffsets[nextCursor]
                            let didExpandCap = !showAllLines && targetOffset >= initialLineCap
                            if didExpandCap {
                                showAllLines = true
                            }
                            if (showAllLines || didExpandCap) && file.lines.count > OrbitVirtualizedDiffTableView.virtualizationThreshold {
                                virtualJumpRow = targetOffset
                                virtualJumpNonce &+= 1
                            } else {
                                onJumpToHunk(targetOffset, didExpandCap)
                            }
                        } label: {
                            Label(
                                OrbitL10n.fmt("Jump Next Hunk (%d hunks)", hunkOffsets.count),
                                systemImage: "arrow.down"
                            )
                        }
                    }

                    Button {
                        onCopyPath()
                    } label: {
                        Label(OrbitL10n.tr("Copy Path"), systemImage: "doc.on.doc")
                    }

                    if let onRequestDiscard, !isStagedScope {
                        Section {
                            Button(role: .destructive, action: onRequestDiscard) {
                                Label(OrbitL10n.tr("Discard Changes…"), systemImage: "arrow.uturn.backward")
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .orbitHitTarget()
                }
                .accessibilityLabel(OrbitL10n.tr("More actions"))
            }
            .background(palette.elevated)

            if isExpanded {
                OrbitHairline()

                if displayedLines.count > OrbitVirtualizedDiffTableView.virtualizationThreshold {
                    let boundedHeight = min(max(360, CGFloat(displayedLines.count) * 21), 540)
                    OrbitVirtualizedDiffTableView(
                        path: file.path,
                        lines: Array(displayedLines),
                        gutterDigits: gutterDigits,
                        jumpToRow: virtualJumpRow,
                        jumpNonce: virtualJumpNonce,
                        palette: palette,
                        dynamicTypeSize: dynamicTypeSize,
                        onQuoteLine: onQuoteLine
                    )
                    .frame(height: boundedHeight)
                    .background(palette.code)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(displayedLines.enumerated()), id: \.offset) { offset, line in
                                diffLineRow(line, gutterWidth: gutterW, minRowWidth: availableWidth)
                                    .id("diff-hunk-\(file.path)-\(offset)")
                            }
                        }
                        .frame(minWidth: availableWidth, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .background(palette.code)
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
                                .accessibilityHidden(true)
                            Text(OrbitL10n.fmt("Show all %d lines", file.lines.count))
                                .font(OrbitTypography.subhead(.medium))
                                .monospacedDigit()
                        }
                        .foregroundStyle(palette.primary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.elevated)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func diffLineRow(_ line: FfiDiffLine, gutterWidth: CGFloat, minRowWidth: CGFloat) -> some View {
        let canQuote = (line.kind == .added || line.kind == .removed || line.kind == .context)

        if line.kind == .hunkHeader {
            HStack(spacing: 0) {
                Text(line.content)
                    .font(OrbitTypography.code(.medium))
                    .foregroundStyle(palette.accentSky)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.leading, OrbitSpacing.sm + 4)
                    .padding(.trailing, OrbitSpacing.sm + 2)
                    .padding(.vertical, 5)
                Spacer(minLength: 0)
            }
            .frame(minWidth: minRowWidth, maxWidth: .infinity, alignment: .leading)
            .background(lineBackground(.hunkHeader))
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(palette.accentSky.opacity(palette.isDark ? 0.72 : 0.65))
                    .frame(width: 2)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(line.content)
        } else {
            Button {
                guard canQuote else { return }
                onQuoteLine(line)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.xs + 2) {
                    Text(line.oldLine.map(String.init) ?? "")
                        .font(OrbitTypography.code(.regular).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .frame(width: gutterWidth, alignment: .trailing)

                    Text(line.newLine.map(String.init) ?? "")
                        .font(OrbitTypography.code(.regular).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .frame(width: gutterWidth, alignment: .trailing)

                    Text(linePrefix(line.kind))
                        .font(OrbitTypography.code(.semibold))
                        .foregroundStyle(prefixColor(line.kind))
                        .frame(width: 10, alignment: .center)

                    Text(line.content.isEmpty ? " " : line.content)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(contentColor(line.kind))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: OrbitSpacing.md)

                    if canQuote {
                        Image(systemName: "text.quote")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted.opacity(0.45))
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, OrbitSpacing.sm + 2)
                .padding(.trailing, OrbitSpacing.sm)
                .padding(.vertical, 3.5)
                .frame(minWidth: minRowWidth, maxWidth: .infinity, alignment: .leading)
                .background(lineBackground(line.kind))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(leadingStripeColor(line.kind))
                        .frame(width: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canQuote)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(for: line))
            .accessibilityHint(canQuote ? OrbitL10n.tr("Double tap to quote line into composer") : "")
        }
    }

    private func accessibilityLabel(for line: FfiDiffLine) -> String {
        let lineNumber = line.newLine ?? line.oldLine
        let numText = lineNumber.map { " \($0)" } ?? ""
        switch line.kind {
        case .added:
            return "+\(numText): \(line.content)"
        case .removed:
            return "-\(numText): \(line.content)"
        case .context:
            return "\(numText.trimmingCharacters(in: .whitespaces)): \(line.content)"
        case .hunkHeader, .meta:
            return line.content
        }
    }

    private func linePrefix(_ kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .meta: return ""
        case .context: return " "
        }
    }

    private func prefixColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added:
            return palette.isDark ? palette.added : Color(hex: "#0B5D40")
        case .removed:
            return palette.isDark ? palette.removed : Color(hex: "#9E1F2E")
        case .hunkHeader:
            return palette.accentSky
        case .meta, .context:
            return palette.fgMuted
        }
    }

    private func leadingStripeColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added:
            return palette.added.opacity(palette.isDark ? 0.65 : 0.70)
        case .removed:
            return palette.removed.opacity(palette.isDark ? 0.65 : 0.70)
        case .hunkHeader:
            return palette.accentSky.opacity(palette.isDark ? 0.72 : 0.65)
        case .meta, .context:
            return Color.clear
        }
    }

    private func contentColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added, .removed, .context:
            return palette.fgPrimary
        case .hunkHeader:
            return palette.accentSky
        case .meta:
            return palette.fgMuted
        }
    }

    private func lineBackground(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added:
            return palette.added.opacity(palette.isDark ? 0.16 : 0.10)
        case .removed:
            return palette.removed.opacity(palette.isDark ? 0.16 : 0.09)
        case .hunkHeader:
            return palette.accentSky.opacity(palette.isDark ? 0.14 : 0.08)
        case .meta:
            return palette.subtleFill.opacity(0.5)
        case .context:
            return Color.clear
        }
    }
}
