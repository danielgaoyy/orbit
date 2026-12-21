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

        if workbench.gitReviewByModeKey[modeKey] != review {
            workbench.gitReviewByModeKey[modeKey] = review
        }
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

    @discardableResult
    public func fetchUntrackedFileDiff(
        path: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> FfiDiffFile? {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let cacheKey = "\(wsKey)::\(trimmed)"
        let startGen = sessionGeneration
        workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey, default: []].insert(trimmed)

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitDiff(hostId: targetHostId, cwd: targetCwd, path: trimmed, staged: false)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: targetHostId, cwd: targetCwd, path: trimmed, staged: false)
        }
        guard session != nil, sessionGeneration == startGen else {
            return workbench.untrackedFileDiffsByKey[cacheKey]
        }
        if let matched = review.diffFiles.first(where: { $0.path == trimmed }) ?? review.diffFiles.first,
           !matched.lines.isEmpty {
            if workbench.untrackedFileDiffsByKey[cacheKey] != matched {
                workbench.untrackedFileDiffsByKey[cacheKey] = matched
            }
            return matched
        }
        return workbench.untrackedFileDiffsByKey[cacheKey]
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
            if workbench.untrackedFileDiffsByKey[cacheKey] != file {
                workbench.untrackedFileDiffsByKey[cacheKey] = file
            }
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

    public func stageGitPaths(
        _ paths: [String],
        all: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStagePaths(hostId: targetHostId, cwd: targetCwd, paths: paths, all: all)
            }
            showToast(all ? OrbitL10n.tr("Staged all changes") : OrbitL10n.tr("Staged file"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitUnstagePaths(
        _ paths: [String],
        all: Bool = false,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitUnstagePaths(hostId: targetHostId, cwd: targetCwd, paths: paths, all: all)
            }
            showToast(all ? OrbitL10n.tr("Unstaged all changes") : OrbitL10n.tr("Unstaged file"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func discardGitFiles(
        _ paths: [String],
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
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitDiscardFiles(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    paths: paths,
                    includeUntracked: includeUntracked
                )
            }
            showToast(OrbitL10n.tr("Discarded changes"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func discardGitPaths(
        _ paths: [String],
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        let targetHostId = resolvedWorkbenchHostId(hostId)
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let scopedReview = gitReview(hostId: targetHostId, cwd: targetCwd, staged: false) ?? activeGitReview
        let untrackedSet = Set(
            (scopedReview?.changedFiles ?? [])
                .filter { $0.untracked || $0.status == "??" || $0.status.lowercased() == "untracked" }
                .map(\.path)
        )
        let hasUntracked = paths.contains(where: { untrackedSet.contains($0) })
        await discardGitFiles(paths, includeUntracked: hasUntracked, hostId: targetHostId, cwd: targetCwd)
    }

    @discardableResult
    public func applyGitHunkPatch(
        filePath: String,
        hunk: OrbitDiffHunk,
        reverse: Bool,
        cached: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            let patch = try OrbitGitPatch.buildSingleHunkPatch(filePath: filePath, hunk: hunk)
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.gitApplyHunkJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    patch: patch,
                    reverse: reverse,
                    cached: cached
                )
            }
            if reverse && cached {
                showToast(OrbitL10n.tr("Unstaged hunk"), style: .success)
            } else if reverse {
                showToast(OrbitL10n.tr("Discarded hunk"), style: .success)
            } else {
                showToast(OrbitL10n.tr("Staged hunk"), style: .success)
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func generateGitCommitMessage(
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            let generated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitGenerateCommitMessage(hostId: targetHostId, cwd: targetCwd)
            }
            return generated.message
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func gitCommitChanges(
        message: String,
        amend: Bool,
        pushAfter: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(OrbitL10n.tr("Commit message cannot be empty"), style: .warning)
            return false
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        do {
            let commitResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitCommit(hostId: targetHostId, cwd: targetCwd, message: trimmed, amend: amend)
            }
            var history = workbench.commitHistoryByWorkspaceKey[wsKey] ?? []
            history.removeAll { $0 == trimmed }
            history.append(trimmed)
            if history.count > 25 {
                history.removeFirst(history.count - 25)
            }
            workbench.commitHistoryByWorkspaceKey[wsKey] = history

            if pushAfter {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitPush(hostId: targetHostId, cwd: targetCwd, remote: nil, branch: nil, setUpstream: true)
                }
                showToast(OrbitL10n.fmt("Committed %@ and pushed", commitResult.shortSha), style: .success)
            } else {
                showToast(
                    amend
                        ? OrbitL10n.fmt("Amended commit %@", commitResult.shortSha)
                        : OrbitL10n.fmt("Committed %@", commitResult.shortSha),
                    style: .success
                )
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func commitStagedChanges(
        message: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        await gitCommitChanges(message: message, amend: false, pushAfter: false, hostId: hostId, cwd: cwd)
    }

    @discardableResult
    public func gitPushCurrentBranch(
        setUpstream: Bool = true,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let stagedMode = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? activeGitReview?.staged ?? false
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitPush(hostId: targetHostId, cwd: targetCwd, remote: nil, branch: nil, setUpstream: setUpstream)
            }
            showToast(OrbitL10n.fmt("Pushed %@ to %@", result.branch, result.remote), style: .success)
            await refreshGitReview(staged: stagedMode, hostId: targetHostId, cwd: targetCwd)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func fetchGitStashes(
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let startGen = sessionGeneration
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStashList(hostId: targetHostId, cwd: targetCwd)
            }
            guard session != nil, sessionGeneration == startGen else { return }
            if workbench.gitStashesByWorkspaceKey[wsKey] != result.entries {
                workbench.gitStashesByWorkspaceKey[wsKey] = result.entries
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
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

    public func popGitStash(
        _ entry: GitStashEntry,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        await gitStashPopOrApply(
            stashRef: entry.stashRef,
            drop: true,
            expectedOid: entry.oid,
            hostId: hostId,
            cwd: cwd
        )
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
