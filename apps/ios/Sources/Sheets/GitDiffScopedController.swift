import SwiftUI

// MARK: - Scoped Race-Guarded Git Review Fetch & Mutations (H-41, H-47)

extension GitDiffWorkspacePanel {
    func checkoutBranchScoped(branch: String, create: Bool) async {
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

    func resetScopedReview() {
        refreshTask?.cancel()
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        projectionTask?.cancel()
        projectionTask = nil
        reviewGeneration &+= 1
        collabMetadataGeneration &+= 1
        activeScope = captureTargetScope()
        scopedCwd = requestedCwd
        confirmedUnstagedReview = nil
        confirmedStagedReview = nil
        expandedOverrides.removeAll()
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
        scheduleProjectionBuild(for: makeProjectionKey())
        refreshTask = Task {
            await refreshScopedGitReview(triggerRemote: true)
            guard !Task.isCancelled else { return }
            await refreshScopedCollabMetadata()
        }
    }

    func refreshScopedGitReview(triggerRemote: Bool) async {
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

        // Extended poll budget (~6.2s) for high-latency relay hosts; also accelerated by `hostChangedSubject` signals.
        let maxAttempts = 24
        for attempt in 0..<maxAttempts {
            guard isCurrent() else { return }
            let seenSignal = hostUpdateSignal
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
                    let statusIsFresh = !triggerRemote || snapshot.statusRevision > (baselines[staged]?.statusRevision ?? 0)
                    if statusIsFresh && !snapshot.isGitRepo && !snapshot.statusReverifyPending {
                        diffUnverified = true
                        diffVerificationError = OrbitL10n.tr("This directory is not a git repository.")
                        return
                    }
                    let diffIsFresh = !triggerRemote || snapshot.diffRevision > (baselines[staged]?.diffRevision ?? 0)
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
            if attempt < maxAttempts - 1 {
                if hostUpdateSignal != seenSignal {
                    continue
                }
                let delayNs: UInt64 = attempt < 8 ? 160_000_000 : 300_000_000
                do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
            }
        }
        guard isCurrent() else { return }
        diffUnverified = true
        diffVerificationError = OrbitL10n.tr("Timed out waiting for the host to verify the diff.")
    }

    func applyGuardedSnapshot(_ snap: FfiGitReview, staged: Bool) -> (pending: Bool, unverifiedError: Bool) {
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

    func refreshScopedCollabMetadata() async {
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

    func isCurrentGitTarget(_ scope: OrbitHostRequestScope, cwd: String) -> Bool {
        !Task.isCancelled && activeScope == scope && store.isScopeCurrent(scope)
            && currentTargetHostId == scope.hostId && currentTargetCwd == cwd && requestedCwd == cwd
    }

    func stageOrUnstageScoped(paths: [String], all: Bool, unstage: Bool) async {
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

    func runGitPushScoped() async {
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

    func runGitDiscardScoped(path: String, includeUntracked: Bool) async {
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

    func generateCommitMessageScoped() async {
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

    func runGitCommitScoped() async {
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

    func saveStashScoped() async {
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

    func applyStashScoped(_ entry: GitStashEntry, pop: Bool) async {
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

    func dropStashScoped(_ entry: GitStashEntry) async {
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

    func createPrScoped() async {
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

    func resolveConflictScoped(file: GitConflictFile, resolution: GitConflictResolution) async {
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

    func performRebaseActionScoped(_ action: String) async {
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
