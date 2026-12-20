import SwiftUI
import UIKit

// MARK: - Git Review Sheet & Inspector (H-41, H-47, H-35)

struct GitDiffSheet: View {
    @ObservedObject var store: OrbitIosStore
    var targetHostId: String? = nil
    var targetRootCwd: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    static func makeVirtualizedDiffTable(
        path: String,
        lines: [FfiDiffLine],
        contentRevision: UInt64,
        gutterDigits: Int,
        jumpToRow: Int?,
        jumpNonce: UInt64,
        palette: OrbitPalette,
        dynamicTypeSize: DynamicTypeSize,
        onQuoteLine: @escaping (FfiDiffLine) -> Void
    ) -> OrbitVirtualizedDiffTableView {
        OrbitVirtualizedDiffTableView(
            path: path,
            lines: lines,
            contentRevision: contentRevision,
            gutterDigits: gutterDigits,
            jumpToRow: jumpToRow,
            jumpNonce: jumpNonce,
            palette: palette,
            dynamicTypeSize: dynamicTypeSize,
            onQuoteLine: onQuoteLine
        )
    }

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GitDiffWorkspacePanel(
            store: store,
            isModalSheet: false,
            onClose: {
                OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                    store.isPadDiffInspectorVisible = false
                }
            }
        )
        .background(palette.drawer)
    }
}

// MARK: - Shared Git Review Workspace Panel

struct GitDiffWorkspacePanel: View {
    @ObservedObject var store: OrbitIosStore
    let isModalSheet: Bool
    let targetHostId: String?
    let targetRootCwd: String?
    let onClose: () -> Void

    @Environment(\.orbitPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    // Scoped Git Review & Race-Guard State (H-41, H-47)
    @State var reviewGeneration: UInt64 = 0
    @State var localReviewVersion: UInt64 = 0
    @State var activeScope: OrbitHostRequestScope? = nil
    @State var scopedCwd: String = ""
    @State var confirmedUnstagedReview: FfiGitReview? = nil
    @State var confirmedStagedReview: FfiGitReview? = nil
    @State var fallbackSessionTurnDiffs: [FfiDiffFile] = []
    @State var cachedProjection = CachedDiffProjection()
    @State var projectionGeneration: UInt64 = 0
    @State var projectionTask: Task<Void, Never>? = nil
    @State var lastConfirmedCwdEpoch: UInt64 = 0
    @State var isLoadingDiff: Bool = false
    @State var isReverifyingDiff: Bool = false
    @State var diffUnverified: Bool = false
    @State var diffVerificationError: String?
    @State var hostUpdateSignal: UInt64 = 0

    // Scoped Collab Metadata (PR, Stashes, Conflicts, Rebase)
    @State var collabMetadataGeneration: UInt64 = 0
    @State var scopedPrStatus: GitPrStatus? = nil
    @State var scopedStashes: [GitStashEntry] = []
    @State var scopedConflicts: [GitConflictFile] = []
    @State var scopedRebaseStatus: GitRebaseStatus? = nil
    @State var refreshTask: Task<Void, Never>? = nil
    @State var pendingJumpTask: Task<Void, Never>? = nil

    enum ActiveInlinePanel: Hashable, Identifiable {
        var id: Self { self }

        case commit
        case push
        case pr
        case stash
        case discard(path: String)
    }

    @State var activePanel: ActiveInlinePanel? = nil
    @State var isMutating: Bool = false
    @State var localError: String? = nil
    @State var expandedOverrides: [String: Bool] = [:]

    // Commit Form State
    @State var commitMessage: String = ""
    @State var commitAmend: Bool = false
    @State var isGeneratingCommitMsg: Bool = false

    // Push Form State (H-41)
    @State var pushRemoteInput: String = ""
    @State var pushBranchInput: String = ""
    @State var pushSetUpstream: Bool = false

    // PR Form State
    @State var prTitleInput: String = ""
    @State var prBodyInput: String = ""
    @State var prBaseBranch: String = "main"
    @State var prDraft: Bool = false

    // Stash Form State
    @State var stashMessageInput: String = ""
    @State var stashIncludeUntracked: Bool = true
    @State var dropConfirmEntry: GitStashEntry? = nil

    // Typed-Filename Discard State (H-41)
    @State var discardConfirmInput: String = ""
    @State var discardIncludeUntracked: Bool = false

    // Branch Creation Alert
    @State var isBranchAlertPresented: Bool = false
    @State var newBranchName: String = ""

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

    var targetHost: FfiHostCard? {
        guard !currentTargetHostId.isEmpty else { return nil }
        return store.hosts.first(where: { $0.hostId == currentTargetHostId })
    }

    var compactTargetHostLabel: String? {
        guard store.hosts.count > 1, !currentTargetHostId.isEmpty else { return nil }
        if let host = targetHost {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: currentTargetHostId, displayName: "", in: store.hosts)
    }

    var currentTargetHostId: String {
        if let targetHostId, !targetHostId.isEmpty { return targetHostId }
        return store.selectedHostId ?? ""
    }

    var requestedCwd: String {
        if let targetRootCwd, !targetRootCwd.isEmpty { return targetRootCwd }
        return currentTargetHostId == store.selectedHostId ? store.activeCwd : "~"
    }

    var currentTargetCwd: String {
        scopedCwd.isEmpty ? requestedCwd : scopedCwd
    }

    var matchesStoreTarget: Bool {
        store.selectedHostId == currentTargetHostId
            && OrbitPathLogic.areCanonicalPathsEqual(store.activeCwd, currentTargetCwd)
    }

    func captureTargetScope() -> OrbitHostRequestScope? {
        store.captureHostScope(hostId: currentTargetHostId.isEmpty ? nil : currentTargetHostId)
    }

    var matchedStoreGitReview: FfiGitReview? {
        guard let review = store.gitReview,
              !currentTargetHostId.isEmpty,
              review.hostId == currentTargetHostId,
              OrbitPathLogic.areCanonicalPathsEqual(review.cwd, currentTargetCwd) else {
            return nil
        }
        return review
    }

    var activeReview: FfiGitReview? {
        switch store.gitReviewScope {
        case .staged:
            return confirmedStagedReview ?? confirmedUnstagedReview ?? matchedStoreGitReview
        case .workingTree, .all:
            return confirmedUnstagedReview ?? confirmedStagedReview ?? matchedStoreGitReview
        }
    }

    var trimmedFilterQuery: String {
        store.diffFileFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func makeProjectionKey() -> DiffProjectionKey {
        let usesStoreFallback = confirmedUnstagedReview == nil && confirmedStagedReview == nil
        let matchedStore = usesStoreFallback ? matchedStoreGitReview : nil
        let storeCacheKey = matchedStore.map { "\($0.hostId)::\(OrbitPathLogic.normalizePath($0.cwd))" }
        let storeRev = matchedStore?.diffRevision ?? 0
        let stagedCacheDigest: [DiffFileDigest] = {
            guard usesStoreFallback, let matchedStore else { return [] }
            let direct = storeCacheKey.flatMap { store.gitStagedDiffCache[$0] }
                ?? store.gitStagedDiffCache["\(matchedStore.hostId)::\(matchedStore.cwd)"]
                ?? []
            return direct.map { DiffFileDigest(file: $0, diffRevision: storeRev) }
        }()
        let unstagedCacheDigest: [DiffFileDigest] = {
            guard usesStoreFallback, let matchedStore else { return [] }
            let direct = storeCacheKey.flatMap { store.gitUnstagedDiffCache[$0] }
                ?? store.gitUnstagedDiffCache["\(matchedStore.hostId)::\(matchedStore.cwd)"]
                ?? []
            return direct.map { DiffFileDigest(file: $0, diffRevision: storeRev) }
        }()
        let fallbackDigest: [DiffFileDigest] = store.gitReviewScope == .all && matchesStoreTarget
            ? fallbackSessionTurnDiffs.map { DiffFileDigest(file: $0) }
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

    func scheduleProjectionBuild(for key: DiffProjectionKey) {
        guard cachedProjection.key != key else { return }
        projectionTask?.cancel()
        projectionTask = nil
        projectionGeneration &+= 1
        let nextRev = projectionGeneration

        let usesStoreFallback = confirmedUnstagedReview == nil && confirmedStagedReview == nil
        let storeFallbackFiles: [FfiDiffFile] = (usesStoreFallback && matchedStoreGitReview != nil)
            ? store.effectiveGitDiffFiles(for: key.scope)
            : []
        let sessionFallbackFiles: [FfiDiffFile] = {
            guard key.scope == .all && key.matchesStoreTarget else { return [] }
            if !fallbackSessionTurnDiffs.isEmpty { return fallbackSessionTurnDiffs }
            return store.agentStage?.sessionTurnDiffs ?? []
        }()
        let input = DiffProjectionBuildInput(
            key: key,
            contentRevision: nextRev,
            unstaged: confirmedUnstagedReview,
            staged: confirmedStagedReview,
            storeFallbackFiles: storeFallbackFiles,
            activeChangedFiles: activeReview?.changedFiles ?? [],
            sessionFallbackFiles: sessionFallbackFiles,
            untrackedLabel: OrbitL10n.tr("Untracked file — stage or open in Files to preview"),
            changedFileFormat: OrbitL10n.tr("Changed file (%@)"),
            unstagedSeparatorLabel: OrbitL10n.tr("Unstaged Changes"),
            stagedSeparatorLabel: OrbitL10n.tr("Staged Changes")
        )

        if input.totalLineCount > GitDiffProjectionBuilder.backgroundOffloadLineThreshold {
            projectionTask = Task { @MainActor in
                let built = await Task.detached(priority: .userInitiated) {
                    GitDiffProjectionBuilder.build(from: input)
                }.value
                guard !Task.isCancelled, projectionGeneration == nextRev else { return }
                cachedProjection = built
            }
        } else {
            cachedProjection = GitDiffProjectionBuilder.build(from: input)
        }
    }

    var displayedError: String? {
        if let err = localError, !err.isEmpty { return err }
        if matchesStoreTarget, let err = store.gitWriteError, !err.isEmpty { return err }
        return nil
    }

    func isFileExpanded(_ path: String, projection: CachedDiffProjection) -> Bool {
        if let explicit = expandedOverrides[path] {
            return explicit
        }
        let autoCollapsed = projection.autoCollapsedByPath[path] ?? GitDiffHeuristics.shouldAutoCollapse(path: path)
        return !autoCollapsed
    }

    private func toggleAllFilteredFiles(projection: CachedDiffProjection, anyExpanded: Bool) {
        OrbitHaptics.trigger(.selection)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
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
        let projection = cachedProjection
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
            scheduleProjectionBuild(for: projectionKey)
            resetScopedReview()
        }
        .onDisappear {
            collabMetadataGeneration &+= 1
            reviewGeneration &+= 1
            projectionGeneration &+= 1
            activeScope = nil
            refreshTask?.cancel()
            refreshTask = nil
            pendingJumpTask?.cancel()
            pendingJumpTask = nil
            projectionTask?.cancel()
            projectionTask = nil
        }
        .onChange(of: projectionKey) { _, nextKey in
            scheduleProjectionBuild(for: nextKey)
        }
        .onReceive(store.hostChangedSubject) { changedHostId in
            guard !currentTargetHostId.isEmpty, changedHostId == currentTargetHostId else { return }
            hostUpdateSignal &+= 1
            if !isLoadingDiff && !isReverifyingDiff && !isMutating {
                refreshTask?.cancel()
                refreshTask = Task {
                    await refreshScopedGitReview(triggerRemote: false)
                }
            }
        }
        .onChange(of: store.hostSelectionEpoch) {
            guard targetHostId == nil else { return }
            resetScopedReview()
        }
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

    func diffStatInk(added: Bool) -> Color {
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
}
