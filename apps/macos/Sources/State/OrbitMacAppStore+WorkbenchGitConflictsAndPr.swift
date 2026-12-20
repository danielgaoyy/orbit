import Foundation

// MARK: - Scoped Pull Request Status/Creation, 3-Way Conflict Resolution & Interactive Rebase (`P2-INSP-01`)

extension OrbitMacAppStore {
    @discardableResult
    public func fetchGitPrStatus(
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> FfiPrStatusView? {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let startGen = sessionGeneration
        workbench.isGitPrStatusLoadingByWorkspaceKey[wsKey] = true
        defer { workbench.isGitPrStatusLoadingByWorkspaceKey.removeValue(forKey: wsKey) }
        do {
            let status = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitPrStatus(hostId: targetHostId, cwd: targetCwd)
            }
            if session != nil, sessionGeneration == startGen {
                workbench.gitPrStatusByWorkspaceKey[wsKey] = status
            }
            return status
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func createPullRequest(
        title: String,
        body: String,
        baseBranch: String?,
        draft: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            showToast(OrbitL10n.tr("Pull request title is required"), style: .warning)
            return false
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let cleanBase = baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let created = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitCreatePr(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    title: cleanTitle,
                    body: body,
                    base: cleanBase?.isEmpty == false ? cleanBase : nil,
                    draft: draft
                )
            }
            let scopeKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
            var existing = ui.sessionCreatedPrsByScope[scopeKey] ?? []
            let repoName = Self.extractRepoSlug(fromPrUrl: created.url)
            let entry = FfiSessionPullRequest(
                url: created.url,
                number: created.number ?? 0,
                repo: repoName,
                title: created.title.isEmpty ? cleanTitle : created.title,
                lastSeq: activeStageStore?.latestSeq ?? 0
            )
            existing.removeAll { $0.url == entry.url || (entry.number > 0 && $0.number == entry.number) }
            existing.insert(entry, at: 0)
            ui.sessionCreatedPrsByScope[scopeKey] = existing

            let label = created.number.map { "PR #\($0)" } ?? OrbitL10n.tr("Pull Request")
            showToast(
                OrbitL10n.fmt("Created %@", label),
                style: .success,
                actionLabel: OrbitL10n.tr("Open PR"),
                actionKind: .openExternalURL(created.url),
                durationSeconds: 6.0
            )
            _ = await fetchGitPrStatus(hostId: targetHostId, cwd: targetCwd)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    private static func extractRepoSlug(fromPrUrl rawUrl: String) -> String {
        guard let comps = URLComponents(string: rawUrl) else { return "" }
        let parts = comps.path.split(separator: "/").map(String.init)
        if parts.count >= 2 {
            return "\(parts[0])/\(parts[1])"
        }
        return comps.host ?? ""
    }

    public func fetchGitConflictDetail(
        path: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> FfiGitConflictContent? {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let startGen = sessionGeneration
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitConflicts(hostId: targetHostId, cwd: targetCwd)
            }
            if session != nil, sessionGeneration == startGen {
                workbench.gitConflictsByWorkspaceKey[wsKey] = result.files
            }
            return result.files.first(where: { $0.path == path })
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func resolveGitConflictBlock(
        path: String,
        blockIndex: UInt32?,
        resolution: GitConflictResolution,
        autoStage: Bool = true,
        expectedSha256: String? = nil,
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
                try core.gitResolveConflict(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    blockIndex: blockIndex,
                    resolution: resolution,
                    autoStage: autoStage,
                    expectedSha256: expectedSha256
                )
            }
            showToast(
                result.summary.isEmpty
                    ? OrbitL10n.fmt("Resolved %@", OrbitPathLogic.basename(path))
                    : result.summary,
                style: .success
            )
            await refreshGitStashesAndConflicts(hostId: targetHostId, cwd: targetCwd)
            await refreshGitReview(staged: stagedMode, hostId: targetHostId, cwd: targetCwd)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func resolveGitConflictWithContent(
        path: String,
        resolvedContent: String,
        expectedBaseHash: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        await resolveGitConflictBlock(
            path: path,
            blockIndex: nil,
            resolution: .manualContent(content: resolvedContent),
            autoStage: true,
            expectedSha256: expectedBaseHash,
            hostId: hostId,
            cwd: cwd
        )
    }

    @discardableResult
    public func fetchGitRebaseStatus(
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> GitRebaseStatus? {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: targetHostId, cwd: targetCwd)
        let startGen = sessionGeneration
        do {
            let status = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitRebaseStatus(hostId: targetHostId, cwd: targetCwd)
            }
            if session != nil, sessionGeneration == startGen {
                workbench.gitRebaseStatusByWorkspaceKey[wsKey] = status
            }
            return status
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func gitContinueOrAbortRebase(
        abort: Bool,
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
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                if abort {
                    try core.gitRebaseAbort(hostId: targetHostId, cwd: targetCwd)
                } else {
                    try core.gitRebaseContinue(hostId: targetHostId, cwd: targetCwd)
                }
            }
            workbench.gitRebaseStatusByWorkspaceKey[wsKey] = outcome.status
            showToast(
                outcome.summary.isEmpty
                    ? (abort ? OrbitL10n.tr("Aborted rebase") : OrbitL10n.tr("Continued rebase"))
                    : outcome.summary,
                style: .success
            )
            await refreshGitStashesAndConflicts(hostId: targetHostId, cwd: targetCwd)
            await refreshGitReview(staged: false, hostId: targetHostId, cwd: targetCwd)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitSkipRebaseStep(
        expectedStep: UInt32? = nil,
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
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitRebaseSkip(hostId: targetHostId, cwd: targetCwd, expectedStep: expectedStep)
            }
            workbench.gitRebaseStatusByWorkspaceKey[wsKey] = outcome.status
            showToast(
                outcome.summary.isEmpty ? OrbitL10n.tr("Skipped rebase commit") : outcome.summary,
                style: .info
            )
            await refreshGitStashesAndConflicts(hostId: targetHostId, cwd: targetCwd)
            await refreshGitReview(staged: false, hostId: targetHostId, cwd: targetCwd)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }
}
