import Foundation

// MARK: - Private Git Branch Wire Decoders

private struct DecodedGitBranchInfo: Decodable {
    let name: String
    let is_current: Bool?
    let upstream: String?
    let checked_out_worktree_path: String?
}

private struct DecodedGitBranchListResult: Decodable {
    let branches: [DecodedGitBranchInfo]
}

// MARK: - Scoped Multi-Host & Split-Safe Git Review, Stash, Rebase, Branch, Conflict & PR Mutations (`P2-INSP-01`)

extension OrbitMacAppStore {
    public func refreshGitReview(
        staged: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let targetHostId = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(Self.nonEmptyPath(cwd) ?? activeCwd) else {
            return
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: normCwd)
        workbench.activeGitReviewStagedByWorkspaceKey[wsKey] = staged
        await refreshGitReviewScoped(hostId: targetHostId, cwd: normCwd, staged: staged)
    }

    func refreshGitReviewScoped(hostId: String, cwd: String, staged: Bool) async {
        guard let core = session?.core,
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
        let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
            hostId: hostId,
            cwd: normCwd,
            staged: staged
        )
        let startGen = sessionGeneration
        if workbench.gitReviewByModeKey[modeKey] == nil {
            workbench.gitReviewPhaseByKey[modeKey] = .loading
        }
        workbench.inFlightGitReviewModeKeys.insert(modeKey)
        defer {
            workbench.inFlightGitReviewModeKeys.remove(modeKey)
        }

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitStatus(hostId: hostId, cwd: normCwd)
            core.fetchGitDiff(hostId: hostId, cwd: normCwd, path: nil, staged: staged)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: hostId, cwd: normCwd, path: nil, staged: staged)
        }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        workbench.setGitReview(review, forModeKey: modeKey)
        workbench.gitReviewPhaseByKey[modeKey] = .loaded

        let stagedCount = review.changedFiles.filter(\.staged).count
        let unstagedCount = review.changedFiles.filter { !$0.staged || $0.untracked }.count
        workbench.gitStagedCountByWorkspaceKey[wsKey] = stagedCount
        workbench.gitUnstagedCountByWorkspaceKey[wsKey] = unstagedCount
        pruneStaleUntrackedDiffs(wsKey: wsKey, review: review)

        if resolvedWorkbenchHostId() == hostId,
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd) {
            let selectedStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? staged
            if selectedStaged == staged, activeGitReview != review {
                activeGitReview = review
            }
            syncDerivedActiveState()
        }
        if !staged {
            await refreshPendingUntrackedDiffsIfNeeded(hostId: hostId, cwd: normCwd)
        }
    }

    func refreshPendingUntrackedDiffsIfNeeded(hostId: String, cwd: String) async {
        guard let core = session?.core else { return }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
        let rawWsKey = "\(hostId)::\(cwd)"
        let pendingPaths = (workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey] ?? [])
            .union(workbench.pendingUntrackedDiffPathsByWorkspaceKey[rawWsKey] ?? [])
        guard !pendingPaths.isEmpty else { return }

        let scopedReview = gitReview(hostId: hostId, cwd: cwd, staged: false)
        let untrackedNow = Set(
            (scopedReview?.changedFiles ?? [])
                .filter { $0.untracked || $0.status == "??" || $0.status.lowercased() == "untracked" }
                .map(\.path)
        )
        let livePaths = pendingPaths.intersection(untrackedNow)
        if rawWsKey != wsKey {
            workbench.pendingUntrackedDiffPathsByWorkspaceKey.removeValue(forKey: rawWsKey)
        }
        if livePaths.isEmpty {
            workbench.pendingUntrackedDiffPathsByWorkspaceKey.removeValue(forKey: wsKey)
            return
        }
        workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey] = livePaths
        let startGen = sessionGeneration
        let fetched: [String: FfiDiffFile] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            var out: [String: FfiDiffFile] = [:]
            for relPath in livePaths {
                let rev = core.gitReviewForMode(hostId: hostId, cwd: cwd, path: relPath, staged: false)
                if let matched = rev.diffFiles.first(where: { $0.path == relPath }) ?? rev.diffFiles.first,
                   !matched.lines.isEmpty {
                    out[relPath] = matched
                }
            }
            return out
        }
        guard session != nil, sessionGeneration == startGen else { return }
        for (relPath, file) in fetched {
            let cacheKey = "\(wsKey)::\(relPath)"
            workbench.setUntrackedFileDiff(file, forKey: cacheKey)
        }
    }

    public func refreshGitStashesAndConflicts(
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let startGen = sessionGeneration

        async let stashesTask: Result<[GitStashEntry], Error> = {
            do {
                let res: GitStashListResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.gitStashList(hostId: targetHostId, cwd: targetCwd)
                }
                return .success(res.entries)
            } catch {
                return .failure(error)
            }
        }()
        async let conflictsTask: Result<[GitConflictFile], Error> = {
            do {
                let res: GitConflictListResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.gitConflicts(hostId: targetHostId, cwd: targetCwd)
                }
                return .success(res.files)
            } catch {
                return .failure(error)
            }
        }()
        async let rebaseTask: GitRebaseStatus? = {
            try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitRebaseStatus(hostId: targetHostId, cwd: targetCwd)
            }
        }()

        let (stashesResult, conflictsResult, rebaseStatus) = await (stashesTask, conflictsTask, rebaseTask)
        guard session != nil, sessionGeneration == startGen else { return }

        if case let .success(stashes) = stashesResult,
           workbench.gitStashesByWorkspaceKey[wsKey] != stashes {
            workbench.gitStashesByWorkspaceKey[wsKey] = stashes
        }
        if case let .success(conflicts) = conflictsResult,
           workbench.gitConflictsByWorkspaceKey[wsKey] != conflicts {
            workbench.gitConflictsByWorkspaceKey[wsKey] = conflicts
        }
        if let rebaseStatus {
            if workbench.gitRebaseStatusByWorkspaceKey[wsKey] != rebaseStatus {
                workbench.gitRebaseStatusByWorkspaceKey[wsKey] = rebaseStatus
            }
        } else if workbench.gitRebaseStatusByWorkspaceKey[wsKey] != nil {
            workbench.gitRebaseStatusByWorkspaceKey.removeValue(forKey: wsKey)
        }
    }

    public func gitStashPush(
        message: String?,
        includeUntracked: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let cleanMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStashSave(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    message: cleanMsg?.isEmpty == false ? cleanMsg : nil,
                    includeUntracked: includeUntracked
                )
            }
            showToast(OrbitL10n.tr("Saved changes to stash"), style: .success)
            await refreshGitStashesAndConflicts(hostId: targetHostId, cwd: targetCwd)
            await refreshGitReview(staged: false, hostId: targetHostId, cwd: targetCwd)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitStashPopOrApply(
        stashRef: String,
        drop: Bool,
        expectedOid: String? = nil,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let scopedStashes = workbench.gitStashesByWorkspaceKey[wsKey] ?? []
        let oid = expectedOid ?? scopedStashes.first(where: { $0.stashRef == stashRef })?.oid
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                if drop {
                    try core.gitStashPop(hostId: targetHostId, cwd: targetCwd, stashRef: stashRef, expectedOid: oid)
                } else {
                    try core.gitStashApply(hostId: targetHostId, cwd: targetCwd, stashRef: stashRef, expectedOid: oid)
                }
            }
            showToast(
                drop ? "\(OrbitL10n.tr("Popped")) \(stashRef)" : "\(OrbitL10n.tr("Applied")) \(stashRef)",
                style: .success
            )
            await refreshGitStashesAndConflicts(hostId: targetHostId, cwd: targetCwd)
            await refreshGitReview(staged: false, hostId: targetHostId, cwd: targetCwd)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitStashDrop(
        stashRef: String,
        expectedOid: String? = nil,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let scopedStashes = workbench.gitStashesByWorkspaceKey[wsKey] ?? []
        let oid = expectedOid ?? scopedStashes.first(where: { $0.stashRef == stashRef })?.oid
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStashDrop(hostId: targetHostId, cwd: targetCwd, stashRef: stashRef, expectedOid: oid)
            }
            showToast("\(OrbitL10n.tr("Dropped")) \(stashRef)", style: .success)
            await refreshGitStashesAndConflicts(hostId: targetHostId, cwd: targetCwd)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitRebaseOnto(
        baseRef: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let target = baseRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            showToast(OrbitL10n.tr("Specify a target branch or ref"), style: .warning)
            return
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitRebaseStart(hostId: targetHostId, cwd: targetCwd, ontoRef: target)
            }
            workbench.gitRebaseStatusByWorkspaceKey[wsKey] = outcome.status
            showToast(
                outcome.summary.isEmpty ? OrbitL10n.fmt("Rebased onto %@", target) : outcome.summary,
                style: outcome.status.conflictedFiles.isEmpty ? .success : .warning
            )
            await refreshGitStashesAndConflicts(hostId: targetHostId, cwd: targetCwd)
            await refreshGitReview(staged: false, hostId: targetHostId, cwd: targetCwd)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    @discardableResult
    public func fetchGitBranches(
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> [OrbitGitBranchRecord] {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return [] }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let startGen = sessionGeneration
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.gitListBranchesJson(hostId: targetHostId, cwd: targetCwd)
            }
            guard let data = json.data(using: .utf8) else { return [] }
            let decoded = try JSONDecoder().decode(DecodedGitBranchListResult.self, from: data)
            let mapped = decoded.branches.map {
                OrbitGitBranchRecord(
                    name: $0.name,
                    isCurrent: $0.is_current ?? false,
                    upstream: $0.upstream,
                    worktreePath: $0.checked_out_worktree_path
                )
            }
            if session != nil, sessionGeneration == startGen {
                workbench.gitBranchesByWorkspaceKey[wsKey] = mapped
            }
            return mapped
        } catch {
            lastActionError = error.localizedDescription
            return workbench.gitBranchesByWorkspaceKey[wsKey] ?? []
        }
    }

    @discardableResult
    public func checkoutGitBranch(
        branch: String,
        create: Bool = false,
        startPoint: String? = nil,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.gitCheckoutBranchJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    branch: trimmed,
                    create: create,
                    startPoint: startPoint
                )
            }
            let normCwd = OrbitProjectMatcher.normalizeProjectPath(targetCwd)
            updateCachedGitBranch(hostId: targetHostId, repoPath: normCwd, branch: trimmed)
            showToast(
                create
                    ? OrbitL10n.fmt("Created & switched to %@", trimmed)
                    : OrbitL10n.fmt("Switched to branch %@", trimmed),
                style: .success
            )
            await fetchGitBranches(hostId: targetHostId, cwd: targetCwd)
            await refreshGitReview(staged: false, hostId: targetHostId, cwd: targetCwd)
            if let core = session?.core {
                await fleet.refreshSidebar(core: core)
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    /// Synchronously patches cached Git branch metadata in `composerParity.gitReposCache`
    /// (direct repo and any nested repo entry) so the new-conversation Composer bar reflects
    /// branch checkouts with zero latency.
    func updateCachedGitBranch(hostId: String, repoPath: String, branch: String) {
        let normRepo = OrbitProjectMatcher.normalizeProjectPath(repoPath)
        guard !hostId.isEmpty, !normRepo.isEmpty else { return }
        let prefix = "\(hostId)::"
        for (key, existing) in composerParity.gitReposCache where key.hasPrefix(prefix) {
            let keyPath = String(key.dropFirst(prefix.count))
            let updatedDirect = (keyPath == normRepo) ? branch : existing.gitBranch
            var changed = (keyPath == normRepo && existing.gitBranch != branch)
            let updatedNested = existing.nestedGitRepos.map { nested -> FfiNestedGitRepo in
                if OrbitProjectMatcher.normalizeProjectPath(nested.path) == normRepo {
                    if nested.gitBranch != branch { changed = true }
                    return FfiNestedGitRepo(
                        path: nested.path,
                        relativePath: nested.relativePath,
                        name: nested.name,
                        gitBranch: branch
                    )
                }
                return nested
            }
            if changed {
                composerParity.gitReposCache[key] = FfiGitReposInspection(
                    path: existing.path,
                    isGitRepo: existing.isGitRepo,
                    gitBranch: updatedDirect,
                    nestedGitRepos: updatedNested
                )
            }
        }
    }
}
