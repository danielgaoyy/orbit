import Foundation

// MARK: - Scoped Workbench Queries & Reactive Projections (`P2-INSP-01`)

extension OrbitMacAppStore {
    public var desktopBridge: OrbitDesktopCore? {
        session?.desktop
    }

    public static func validNonHomeCwd(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw != "~" else { return nil }
        let norm = OrbitMacWorkbenchDomainStore.normalizeCwd(raw)
        guard !norm.isEmpty, norm != "~" else { return nil }
        return norm
    }

    public func resolveWorkspaceId(
        hostId: String?,
        agentId: String? = nil,
        cwd: String?
    ) -> String? {
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty else {
            return nil
        }
        let cleanAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        guard let normCwd = Self.validNonHomeCwd(cwd) else {
            return nil
        }

        if let aid = cleanAgentId {
            let scope = OrbitSessionScopeKey(hostId: hid, agentId: aid)
            if let stageWs = stagePool.existingStoreUntracked(for: scope)?.agentCard?.workspaceId,
               !stageWs.isEmpty {
                return stageWs
            }
            if let convWs = resolvedConversationWorkspaceId(hostId: hid, agentId: aid),
               !convWs.isEmpty {
                return convWs
            }
        }

        if let workspaces = fleet.hostDetailsById[hid]?.workspaces {
            let activeWorkspaces = workspaces.filter { $0.archivedAtRfc3339 == nil }
            if let exactCwd = activeWorkspaces.first(where: {
                !$0.workspaceId.isEmpty && OrbitMacWorkbenchDomainStore.normalizeCwd($0.cwd) == normCwd
            }) {
                return exactCwd.workspaceId
            }
            if let sourceMatch = activeWorkspaces.first(where: {
                !$0.workspaceId.isEmpty
                    && $0.sourceCwd.map({ OrbitMacWorkbenchDomainStore.normalizeCwd($0) == normCwd }) == true
            }) {
                return sourceMatch.workspaceId
            }
        }

        if let sidebar = fleet.sidebar {
            for project in sidebar.projects where project.hostId == hid {
                if let matched = project.workspaces.first(where: {
                    !$0.workspaceId.isEmpty && OrbitMacWorkbenchDomainStore.normalizeCwd($0.cwd) == normCwd
                }) {
                    return matched.workspaceId
                }
            }
        }
        return nil
    }

    public var activeWorkspaceId: String? {
        if let wsId = activeAgent?.workspaceId, !wsId.isEmpty {
            return wsId
        }
        if isDraftNewSession,
           let draftWs = composerParity.draftWorkspaceId,
           !draftWs.isEmpty {
            return draftWs
        }
        let hostId = activeScope?.hostId ?? activeComposerHostId
        return resolveWorkspaceId(hostId: hostId, agentId: activeScope?.agentId, cwd: activeCwd)
    }

    public func workspaceStorageKey(hostId: String? = nil, cwd: String? = nil) -> String {
        let hid = Self.nonEmptyTrimmed(hostId) ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId ?? ""
        let resolvedCwd = OrbitMacWorkbenchDomainStore.normalizeCwd(Self.nonEmptyPath(cwd) ?? activeCwd)
        return "\(hid)::\(resolvedCwd)"
    }

    public func workspaceFiles(hostId: String?, cwd: String?) -> [String] {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return []
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        if let cached = workbench.workspaceFilesByKey[key] {
            return cached
        }
        if hid == (fleet.selectedHostId ?? fleet.hosts.first?.hostId),
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd) {
            return activeWorkspaceFiles
        }
        return []
    }

    public func workspaceFilesPhase(hostId: String?, cwd: String?) -> OrbitLoadPhase {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return .idle
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        return workbench.workspaceFilesPhaseByKey[key] ?? .idle
    }

    public func requestWorkspaceFiles(hostId: String?, cwd: String?, force: Bool = false) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        if !force,
           workbench.workspaceFilesPhaseByKey[key] == .loaded,
           !(workbench.workspaceFilesByKey[key] ?? []).isEmpty {
            return
        }
        if !force && workbench.inFlightWorkspaceFilesKeys.contains(key) {
            return
        }
        Task { @MainActor [weak self] in
            await self?.refreshWorkspaceFilesScoped(hostId: hid, cwd: normCwd, force: force)
        }
    }

    func refreshWorkspaceFilesScoped(hostId: String, cwd: String, force: Bool) async {
        guard let core = session?.core,
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
        if !force && workbench.inFlightWorkspaceFilesKeys.contains(key) {
            return
        }
        workbench.inFlightWorkspaceFilesKeys.insert(key)
        workspaceFilesLoadingKey = key
        let startGen = sessionGeneration
        if (workbench.workspaceFilesByKey[key] ?? []).isEmpty {
            workbench.workspaceFilesPhaseByKey[key] = .loading
        }
        defer {
            workbench.inFlightWorkspaceFilesKeys.remove(key)
            if workspaceFilesLoadingKey == key {
                workspaceFilesLoadingKey = nil
            }
        }

        let files: [String]? = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
            let cached = core.workspaceFiles(hostId: hostId, cwd: normCwd)
            if force || cached.isEmpty {
                core.fetchWorkspaceFiles(hostId: hostId, cwd: normCwd)
            }
            return cached
        }
        guard let files, !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        workbench.setWorkspaceFiles(files, forKey: key)
        let hostOnline: Bool = {
            guard let card = fleet.hostDetailsById[hostId]?.host ?? fleet.hosts.first(where: { $0.hostId == hostId }) else {
                return false
            }
            return card.connectionState == .onlineDirect || card.connectionState == .onlineRelay
        }()
        if !files.isEmpty || !hostOnline {
            workbench.workspaceFilesPhaseByKey[key] = .loaded
        } else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let self,
                      self.session != nil,
                      self.sessionGeneration == startGen,
                      self.workbench.workspaceFilesPhaseByKey[key] == .loading,
                      let latestCore = self.session?.core else { return }
                let rechecked = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    latestCore.workspaceFiles(hostId: hostId, cwd: normCwd)
                }
                guard self.sessionGeneration == startGen else { return }
                self.workbench.setWorkspaceFiles(rechecked, forKey: key)
                self.workbench.workspaceFilesPhaseByKey[key] = .loaded
                self.syncActiveWorkspaceFilesIfMatching(hostId: hostId, normCwd: normCwd, files: rechecked)
            }
        }
        syncActiveWorkspaceFilesIfMatching(hostId: hostId, normCwd: normCwd, files: files)
    }

    func syncActiveWorkspaceFilesIfMatching(hostId: String, normCwd: String, files: [String]) {
        let currentHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        guard currentHost == hostId, OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd) else {
            return
        }
        workspaceFilesLoadedKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
        if activeWorkspaceFiles != files {
            activeWorkspaceFiles = files
            workspaceFilesVersion &+= 1
        }
    }

    public func gitReview(hostId: String?, cwd: String?, staged: Bool = false) -> FfiGitReviewSnapshot? {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return nil
        }
        let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(hostId: hid, cwd: normCwd, staged: staged)
        if let cached = workbench.gitReviewByModeKey[modeKey] {
            return cached
        }
        if hid == (fleet.selectedHostId ?? fleet.hosts.first?.hostId),
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd),
           let active = activeGitReview,
           active.staged == staged {
            return active
        }
        return nil
    }

    public func gitReviewPhase(hostId: String?, cwd: String?, staged: Bool = false) -> OrbitLoadPhase {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return .idle
        }
        let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(hostId: hid, cwd: normCwd, staged: staged)
        return workbench.gitReviewPhaseByKey[modeKey] ?? .idle
    }

    public func requestGitReview(hostId: String?, cwd: String?, staged: Bool = false) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        workbench.activeGitReviewStagedByWorkspaceKey[wsKey] = staged
        Task { @MainActor [weak self] in
            await self?.refreshGitReviewScoped(hostId: hid, cwd: normCwd, staged: staged)
        }
    }

    public func gitStashes(hostId: String? = nil, cwd: String? = nil) -> [FfiGitStashEntry] {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return [] }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: targetCwd)
        return workbench.gitStashesByWorkspaceKey[wsKey] ?? []
    }

    public func gitConflicts(hostId: String? = nil, cwd: String? = nil) -> [FfiGitConflictFile] {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return [] }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: targetCwd)
        return workbench.gitConflictsByWorkspaceKey[wsKey] ?? []
    }

    public func gitRebaseStatus(hostId: String? = nil, cwd: String? = nil) -> FfiGitRebaseStatus? {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: targetCwd)
        return workbench.gitRebaseStatusByWorkspaceKey[wsKey]
    }

    public func gitBranches(hostId: String? = nil, cwd: String? = nil) -> [FfiGitBranchInfo] {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return [] }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: targetCwd)
        return workbench.gitBranchesByWorkspaceKey[wsKey] ?? []
    }

    public func gitPrStatus(hostId: String? = nil, cwd: String? = nil) -> OrbitGitPrStatusSnapshot? {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: targetCwd)
        return workbench.gitPrStatusByWorkspaceKey[wsKey]
    }

    public func workspaceBoard(hostId: String?, workspaceId: String?) -> FfiWorkspaceBoard? {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return nil
        }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hid, workspaceId: wsId)
        return workbench.workspaceBoardByKey[key] ?? fleet.hostDetailsById[hid]?.workspaceBoards[wsId]
    }

    public func workspaceBoardPhase(hostId: String?, workspaceId: String?) -> OrbitLoadPhase {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return .idle
        }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hid, workspaceId: wsId)
        if let phase = workbench.workspaceBoardPhaseByKey[key] {
            return phase
        }
        return fleet.hostDetailsById[hid]?.workspaceBoards[wsId] != nil ? .loaded : .idle
    }

    public func requestWorkspaceBoard(hostId: String?, workspaceId: String?) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return
        }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hid, workspaceId: wsId)
        guard !workbench.inFlightWorkspaceBoardKeys.contains(key) else { return }
        Task { @MainActor [weak self] in
            await self?.refreshWorkspaceBoardScoped(hostId: hid, workspaceId: wsId)
        }
    }

    public static func filterWorkspacePreferredArtifacts(
        _ allArtifacts: [FfiArtifactSummary],
        workspaceId: String?
    ) -> [FfiArtifactSummary] {
        guard !allArtifacts.isEmpty else { return [] }
        if let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines), !wsId.isEmpty {
            let matching = allArtifacts.filter { $0.workspaceId == wsId }
            if !matching.isEmpty {
                return matching
            }
        }
        return allArtifacts
    }

    public func artifacts(hostId: String?, workspaceId: String? = nil) -> [FfiArtifactSummary] {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return [] }
        let source = workbench.artifactsByHost[hid] ?? fleet.hostDetailsById[hid]?.artifacts ?? []
        return Self.filterWorkspacePreferredArtifacts(source, workspaceId: workspaceId)
    }

    public func requestArtifacts(hostId: String?, workspaceId: String? = nil) {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return }
        guard !workbench.inFlightArtifactHosts.contains(hid) else { return }
        Task { @MainActor [weak self] in
            await self?.refreshArtifactsScoped(hostId: hid, workspaceId: workspaceId)
        }
    }

    public func workspaceScripts(hostId: String?, workspaceId: String?) -> [FfiWorkspaceScriptInfo] {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return []
        }
        let key = "\(hid)::\(wsId)"
        return workbench.workspaceScriptsByKey[key] ?? fleet.hostDetailsById[hid]?.workspaceScripts?[wsId] ?? []
    }

    public func requestWorkspaceScripts(hostId: String?, workspaceId: String?) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return
        }
        Task { @MainActor [weak self] in
            await self?.refreshWorkspaceScriptsScoped(hostId: hid, workspaceId: wsId)
        }
    }

    // MARK: - Reactive Event Drain Projection Helpers (`GitChanged` & `HostChanged`)

    func drainGitWorkspaceInvalidations(
        _ gitWorkspaces: [OrbitCoreInvalidationBatch.GitKey: UInt64],
        core: OrbitMobileCore
    ) async {
        struct GitFetchReq: Sendable {
            let hostId: String
            let normCwd: String
            let wsKey: String
            let includeStaged: Bool
        }
        struct GitFetchOut: Sendable {
            let req: GitFetchReq
            let files: [String]
            let unstaged: FfiGitReview
            let staged: FfiGitReview?
        }

        var seenKeys = Set<String>()
        var requests: [GitFetchReq] = []
        let activeHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        for gitKey in gitWorkspaces.keys {
            guard !gitKey.hostId.isEmpty,
                  let normCwd = Self.validNonHomeCwd(gitKey.cwd) else {
                continue
            }
            let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: gitKey.hostId, cwd: normCwd)
            guard seenKeys.insert(wsKey).inserted else { continue }
            let stagedModeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: gitKey.hostId,
                cwd: normCwd,
                staged: true
            )
            let isActiveMatch = (activeHost == gitKey.hostId)
                && OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd)
            let userSelectedStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey]
                ?? (isActiveMatch ? (activeGitReview?.staged ?? false) : false)
            let includeStaged = userSelectedStaged
                || workbench.gitReviewByModeKey[stagedModeKey] != nil
                || workbench.gitReviewPhaseByKey[stagedModeKey] == .loading
            requests.append(
                GitFetchReq(
                    hostId: gitKey.hostId,
                    normCwd: normCwd,
                    wsKey: wsKey,
                    includeStaged: includeStaged
                )
            )
        }
        guard !requests.isEmpty else { return }

        let frozenRequests = requests
        let startGen = sessionGeneration
        let outputs: [GitFetchOut] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            frozenRequests.map { req in
                let files = core.workspaceFiles(hostId: req.hostId, cwd: req.normCwd)
                let unstaged = core.gitReviewForMode(hostId: req.hostId, cwd: req.normCwd, path: nil, staged: false)
                let staged = req.includeStaged
                    ? core.gitReviewForMode(hostId: req.hostId, cwd: req.normCwd, path: nil, staged: true)
                    : nil
                return GitFetchOut(req: req, files: files, unstaged: unstaged, staged: staged)
            }
        }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        let currentActiveHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        for out in outputs {
            let wsKey = out.req.wsKey
            workbench.setWorkspaceFiles(out.files, forKey: wsKey)
            if workbench.workspaceFilesPhaseByKey[wsKey] != .loaded {
                workbench.workspaceFilesPhaseByKey[wsKey] = .loaded
            }
            syncActiveWorkspaceFilesIfMatching(hostId: out.req.hostId, normCwd: out.req.normCwd, files: out.files)

            let unstagedKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: out.req.hostId,
                cwd: out.req.normCwd,
                staged: false
            )
            if workbench.gitReviewByModeKey[unstagedKey] != out.unstaged {
                workbench.gitReviewByModeKey[unstagedKey] = out.unstaged
            }
            if workbench.gitReviewPhaseByKey[unstagedKey] != .loaded {
                workbench.gitReviewPhaseByKey[unstagedKey] = .loaded
            }

            if let stagedReview = out.staged {
                let stagedKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                    hostId: out.req.hostId,
                    cwd: out.req.normCwd,
                    staged: true
                )
                if workbench.gitReviewByModeKey[stagedKey] != stagedReview {
                    workbench.gitReviewByModeKey[stagedKey] = stagedReview
                }
                if workbench.gitReviewPhaseByKey[stagedKey] != .loaded {
                    workbench.gitReviewPhaseByKey[stagedKey] = .loaded
                }
            }

            let stagedCount = out.unstaged.changedFiles.filter(\.staged).count
            let unstagedCount = out.unstaged.changedFiles.filter { !$0.staged || $0.untracked }.count
            if workbench.gitStagedCountByWorkspaceKey[wsKey] != stagedCount {
                workbench.gitStagedCountByWorkspaceKey[wsKey] = stagedCount
            }
            if workbench.gitUnstagedCountByWorkspaceKey[wsKey] != unstagedCount {
                workbench.gitUnstagedCountByWorkspaceKey[wsKey] = unstagedCount
            }
            pruneStaleUntrackedDiffs(wsKey: wsKey, review: out.unstaged)

            if currentActiveHost == out.req.hostId,
               OrbitPathLogic.areCanonicalPathsEqual(activeCwd, out.req.normCwd) {
                let selectedStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey]
                    ?? activeGitReview?.staged
                    ?? false
                let preferred = selectedStaged ? (out.staged ?? out.unstaged) : out.unstaged
                if activeGitReview != preferred {
                    activeGitReview = preferred
                }
                syncDerivedActiveState()
                if !selectedStaged {
                    await refreshPendingUntrackedDiffsIfNeeded(hostId: out.req.hostId, cwd: out.req.normCwd)
                }
            }
        }
    }

    func syncHostWorkbenchProjections(forHostId hostId: String, core: OrbitMobileCore) async {
        guard !hostId.isEmpty else { return }
        let startGen = sessionGeneration
        let hostDetail = fleet.hostDetailsById[hostId]

        if let detail = hostDetail {
            if composerParity.acpAgentsByHost[hostId] != detail.acpAgents {
                composerParity.acpAgentsByHost[hostId] = detail.acpAgents
            }
            if composerParity.profilesByHost[hostId] == nil {
                composerParity.profilesByHost[hostId] = []
            }
        }

        await reconcileTerminalPlaceholders(forHostId: hostId)
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        let hostPrefix = "\(hostId)::"
        var boardWorkspaceIds = Set<String>()
        for key in workbench.workspaceBoardByKey.keys where key.hasPrefix(hostPrefix) {
            boardWorkspaceIds.insert(String(key.dropFirst(hostPrefix.count)))
        }
        for key in workbench.workspaceBoardPhaseByKey.keys where key.hasPrefix(hostPrefix) {
            boardWorkspaceIds.insert(String(key.dropFirst(hostPrefix.count)))
        }
        if let detailBoards = hostDetail?.workspaceBoards {
            for (wsId, snap) in detailBoards where !wsId.isEmpty {
                let bKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: wsId)
                if workbench.workspaceBoardByKey[bKey] != snap {
                    workbench.workspaceBoardByKey[bKey] = snap
                }
                if workbench.workspaceBoardPhaseByKey[bKey] != .loaded {
                    workbench.workspaceBoardPhaseByKey[bKey] = .loaded
                }
                boardWorkspaceIds.insert(wsId)
            }
        }
        let activeHost = activeScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        if activeHost == hostId, let activeWs = activeWorkspaceId, !activeWs.isEmpty {
            boardWorkspaceIds.insert(activeWs)
        }
        boardWorkspaceIds.remove("")

        if let scriptsMap = hostDetail?.workspaceScripts {
            for (wsId, scripts) in scriptsMap where !wsId.isEmpty {
                let sKey = "\(hostId)::\(wsId)"
                if workbench.workspaceScriptsByKey[sKey] != scripts {
                    workbench.workspaceScriptsByKey[sKey] = scripts
                }
            }
        }

        let boardIdsToRead = Array(boardWorkspaceIds)
        let fallbackArtifacts = hostDetail?.artifacts ?? []
        let detailArtifactsUnchanged = hostDetail != nil
            && workbench.artifactsByHost[hostId] == fallbackArtifacts
        let shouldQueryListArtifacts = sidePanel.isOpen || !detailArtifactsUnchanged

        if boardIdsToRead.isEmpty && !shouldQueryListArtifacts {
            syncActiveWorkbenchSingletonsFromCaches()
            return
        }

        let fetched: (boards: [String: FfiWorkspaceBoardSnapshot], artifacts: [FfiArtifactSummary]) =
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                var boardsOut: [String: FfiWorkspaceBoardSnapshot] = [:]
                for wsId in boardIdsToRead {
                    if let snap = core.workspaceBoard(hostId: hostId, workspaceId: wsId) {
                        boardsOut[wsId] = snap
                    }
                }
                let arts: [FfiArtifactSummary]
                if shouldQueryListArtifacts {
                    arts = (try? core.listArtifacts(hostId: hostId, workspaceId: nil, agentId: nil)) ?? fallbackArtifacts
                } else {
                    arts = fallbackArtifacts
                }
                return (boardsOut, arts)
            }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        for (wsId, snap) in fetched.boards {
            let bKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: wsId)
            if workbench.workspaceBoardByKey[bKey] != snap {
                workbench.workspaceBoardByKey[bKey] = snap
            }
            if workbench.workspaceBoardPhaseByKey[bKey] != .loaded {
                workbench.workspaceBoardPhaseByKey[bKey] = .loaded
            }
        }

        if shouldQueryListArtifacts {
            applyHostArtifactsAndInvalidateStaleDetails(hostId: hostId, allArtifacts: fetched.artifacts)
        }
        syncActiveWorkbenchSingletonsFromCaches()
    }

    func applyHostArtifactsAndInvalidateStaleDetails(
        hostId: String,
        allArtifacts: [FfiArtifactSummary]
    ) {
        if workbench.artifactsByHost[hostId] != allArtifacts {
            workbench.artifactsByHost[hostId] = allArtifacts
        }
        var staleOpenArtifactIds: [String] = []
        for art in allArtifacts {
            let latestKey = "\(hostId)::\(art.artifactId)::latest"
            if let cachedDetail = workbench.artifactDetailByCacheKey[latestKey],
               cachedDetail.summary.version != art.version {
                workbench.removeArtifactDetail(cacheKey: latestKey)
                if activeArtifactDetail?.summary.artifactId == art.artifactId,
                   activeArtifactDetail?.summary.version != art.version {
                    activeArtifactDetail = nil
                }
                if sidePanel.isOpen,
                   (sidePanel.activeTab?.kind == .artifacts || sidePanel.splitSecondaryTab?.kind == .artifacts) {
                    staleOpenArtifactIds.append(art.artifactId)
                }
            }
        }
        if !staleOpenArtifactIds.isEmpty {
            for artId in staleOpenArtifactIds {
                Task { @MainActor [weak self] in
                    _ = await self?.loadArtifactDetailForTab(artifactId: artId, version: nil, hostId: hostId)
                }
            }
        }
    }

    func syncActiveWorkbenchSingletonsFromCaches() {
        let hostId = activeScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        guard let hostId, !hostId.isEmpty else {
            workspaceFilesLoadedKey = nil
            if activeGitReview != nil { activeGitReview = nil }
            if !activeWorkspaceFiles.isEmpty {
                activeWorkspaceFiles = []
                workspaceFilesVersion &+= 1
            }
            if activeWorkspaceBoard != nil { activeWorkspaceBoard = nil }
            if !activeWorkspaceScripts.isEmpty { activeWorkspaceScripts = [] }
            if !activeArtifacts.isEmpty { activeArtifacts = [] }
            if activeArtifactDetail != nil { activeArtifactDetail = nil }
            return
        }

        if let normCwd = Self.validNonHomeCwd(activeCwd) {
            let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
            if let cachedFiles = workbench.workspaceFilesByKey[wsKey] {
                workspaceFilesLoadedKey = wsKey
                if activeWorkspaceFiles != cachedFiles {
                    activeWorkspaceFiles = cachedFiles
                    workspaceFilesVersion &+= 1
                }
            } else {
                workspaceFilesLoadedKey = nil
                if !activeWorkspaceFiles.isEmpty {
                    activeWorkspaceFiles = []
                    workspaceFilesVersion &+= 1
                }
            }
            let preferStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
            let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: hostId,
                cwd: normCwd,
                staged: preferStaged
            )
            if let cachedReview = workbench.gitReviewByModeKey[modeKey] {
                if activeGitReview != cachedReview {
                    activeGitReview = cachedReview
                }
            } else if activeGitReview != nil {
                activeGitReview = nil
            }
        } else {
            workspaceFilesLoadedKey = nil
            if activeGitReview != nil { activeGitReview = nil }
            if !activeWorkspaceFiles.isEmpty {
                activeWorkspaceFiles = []
                workspaceFilesVersion &+= 1
            }
        }

        let wsId = activeWorkspaceId
        if let wsId, !wsId.isEmpty {
            let bKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: wsId)
            let nextBoard = workbench.workspaceBoardByKey[bKey] ?? fleet.hostDetailsById[hostId]?.workspaceBoards[wsId]
            if activeWorkspaceBoard != nextBoard {
                activeWorkspaceBoard = nextBoard
            }
            let nextScripts = workbench.workspaceScriptsByKey["\(hostId)::\(wsId)"]
                ?? fleet.hostDetailsById[hostId]?.workspaceScripts?[wsId]
                ?? []
            if activeWorkspaceScripts != nextScripts {
                activeWorkspaceScripts = nextScripts
            }
        } else {
            if activeWorkspaceBoard != nil { activeWorkspaceBoard = nil }
            if !activeWorkspaceScripts.isEmpty { activeWorkspaceScripts = [] }
        }

        let hostArtifacts = workbench.artifactsByHost[hostId] ?? fleet.hostDetailsById[hostId]?.artifacts ?? []
        let nextArtifacts = Self.filterWorkspacePreferredArtifacts(hostArtifacts, workspaceId: wsId)
        if activeArtifacts != nextArtifacts {
            activeArtifacts = nextArtifacts
        }
    }

    func pruneStaleUntrackedDiffs(wsKey: String, review: FfiGitReview) {
        let liveUntrackedPaths = Set(
            review.changedFiles
                .filter { $0.untracked || $0.status == "??" || $0.status.lowercased() == "untracked" }
                .map(\.path)
        )
        let wsPrefix = "\(wsKey)::"
        let staleCacheKeys = workbench.untrackedFileDiffsByKey.keys.filter { key in
            guard key.hasPrefix(wsPrefix) else { return false }
            let relPath = String(key.dropFirst(wsPrefix.count))
            return !liveUntrackedPaths.contains(relPath)
        }
        for key in staleCacheKeys {
            workbench.untrackedFileDiffsByKey.removeValue(forKey: key)
        }
    }

    func resolvedWorkbenchHostId(_ explicitHostId: String? = nil) -> String? {
        if let explicitHostId = Self.nonEmptyTrimmed(explicitHostId) {
            return explicitHostId
        }
        return fleet.selectedHostId ?? fleet.hosts.first?.hostId
    }

    func resolvedCwd(hostId: String, agentId: String) -> String {
        if let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId),
           let agent = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == wireAgentId }),
           !agent.cwd.isEmpty {
            return agent.cwd
        }
        return activeCwd
    }
}
