import Foundation

// MARK: - Private Wire Decoders (Workspace Symbols & Git Repo Inspection)

private struct MentionSearchBatch: Sendable {
    let base: [FfiMentionCandidate]
    let symbols: [FfiMentionCandidate]
}

private struct DecodedWorkspaceSymbolEntry: Decodable {
    let name: String
    let kind: String
    let path: String
    let start_line: UInt32
    let end_line: UInt32
    let signature: String?
    let container: String?
    let language: String
}

private struct DecodedWorkspaceSymbolsView: Decodable {
    let symbols: [DecodedWorkspaceSymbolEntry]
}

private struct DecodedNestedGitRepo: Decodable {
    let path: String
    let relative_path: String
    let name: String
    let git_branch: String?
}

private struct DecodedGitReposInspectionView: Decodable {
    let path: String
    let is_git_repo: Bool
    let git_branch: String?
    let nested_git_repos: [DecodedNestedGitRepo]
}

// MARK: - Queued Prompts, Autonomous Goals, ACP/Profiles, Launchpad Drafts & Ranked Mentions

extension OrbitMacAppStore {
    // MARK: - Queued Prompts Strip Actions

    public func steerQueuedPrompt(hostId: String, agentId: String, queueId: String) {
        guard !hostId.isEmpty, !agentId.isEmpty, !queueId.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.flushQueuedPromptNow(hostId: hostId, agentId: agentId, queueId: queueId)
            }
            guard let self, self.session != nil else { return }
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            if let stage = self.stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            self.syncDerivedActiveState()
        }
    }

    public func removeQueuedPrompt(hostId: String, agentId: String, queueId: String) {
        guard !hostId.isEmpty, !agentId.isEmpty, !queueId.isEmpty, let core = session?.core else { return }
        let desktop = session?.desktop
        Task { @MainActor [weak self] in
            do {
                if let desktop {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.removeQueuedPromptConfirmed(hostId: hostId, agentId: agentId, queueId: queueId)
                    }
                } else {
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.removeQueuedPrompt(hostId: hostId, agentId: agentId, queueId: queueId)
                    }
                }
                guard let self, self.session != nil else { return }
                await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                self.syncDerivedActiveState()
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func editQueuedPrompt(
        hostId: String,
        agentId: String,
        item: FfiQueuedPrompt,
        onRestored: ((_ text: String, _ badges: [FfiPromptBadge]) -> Void)? = nil
    ) {
        guard !hostId.isEmpty, !agentId.isEmpty, !item.queueId.isEmpty, let core = session?.core else { return }
        let desktop = session?.desktop
        let expectedDraftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)

        Task { @MainActor [weak self] in
            do {
                if let desktop {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.removeQueuedPromptConfirmed(
                            hostId: hostId,
                            agentId: agentId,
                            queueId: item.queueId
                        )
                    }
                } else {
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.removeQueuedPrompt(hostId: hostId, agentId: agentId, queueId: item.queueId)
                    }
                }
                guard let self, self.session != nil else { return }
                let restoredText = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                if let onRestored {
                    onRestored(restoredText, item.badges)
                } else if self.composer.activeDraftKey == expectedDraftKey {
                    let existingText = self.composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !restoredText.isEmpty {
                        self.composer.text = existingText.isEmpty
                            ? restoredText
                            : "\(restoredText)\n\n\(self.composer.text)"
                    }
                    let existingPaths = Set(
                        self.activeRichAttachments.compactMap {
                            $0.referencePath?.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    )
                    let restoredAttachments = Self.restoredRichAttachments(
                        from: item.badges,
                        existingPaths: existingPaths
                    )
                    for attachment in restoredAttachments {
                        self.addRichAttachment(attachment, forDraftKey: expectedDraftKey)
                    }
                    if self.activeComposerSlashDirective == nil,
                       let slashBadge = item.badges.first(where: { $0.kind == "slash" }),
                       let parsed = OrbitSlashDirectiveKind.parse(slashBadge.label) {
                        self.setComposerSlashDirective(parsed)
                    } else {
                        self.scheduleComposerDraftPersist()
                    }
                }
                await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                self.syncDerivedActiveState()
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func reorderQueuedPromptsAsync(hostId: String, agentId: String, orderedIds: [String]) async {
        guard !hostId.isEmpty, !agentId.isEmpty, !orderedIds.isEmpty, let core = session?.core else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.reorderQueuedPrompts(hostId: hostId, agentId: agentId, queueIds: orderedIds)
        }
        guard session != nil else { return }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
        syncDerivedActiveState()
    }

    public func reorderQueuedPrompts(hostId: String, agentId: String, orderedIds: [String]) {
        guard !hostId.isEmpty, !agentId.isEmpty, !orderedIds.isEmpty, session?.core != nil else { return }
        Task { @MainActor [weak self] in
            await self?.reorderQueuedPromptsAsync(hostId: hostId, agentId: agentId, orderedIds: orderedIds)
        }
    }

    // MARK: - Autonomous Goal Lifecycle Actions

    public func activeGoalForSession(hostId: String, agentId: String) -> FfiGoalRunRecord? {
        OrbitMacStageOverviewLogic.activeGoal(
            for: agentId,
            in: fleet.hostDetailsById[hostId]
        )
    }

    public func dockGoalForSession(hostId: String, agentId: String) -> FfiGoalRunRecord? {
        guard let detail = fleet.hostDetailsById[hostId] else { return nil }
        if let active = detail.goalRuns.first(where: {
            $0.agentId == agentId && ($0.status == .running || $0.status == .verifying || $0.status == .paused)
        }) {
            return active
        }
        let matchesActiveSession = activeScope == nil
            || activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        return detail.goalRuns
            .filter { run in
                guard run.agentId == agentId else { return false }
                switch run.status {
                case .succeeded:
                    return true
                case .failed, .canceled:
                    return matchesActiveSession
                case .running, .verifying, .paused:
                    return false
                }
            }
            .max(by: { lhs, rhs in
                let lhsTs = lhs.finishedAtMs ?? lhs.updatedAtMs
                let rhsTs = rhs.finishedAtMs ?? rhs.updatedAtMs
                return lhsTs < rhsTs
            })
    }

    public func startAutonomousGoal(
        hostId: String,
        agentId: String,
        objective: String,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64,
        criteria: [String]
    ) async {
        await startAutonomousGoal(
            hostId: hostId,
            agentId: agentId,
            objective: objective,
            verifyCommand: verifyCommand,
            maxIterations: maxIterations,
            maxDurationSecs: maxDurationSecs,
            criteria: criteria,
            replaceExisting: false
        )
    }

    public func startAutonomousGoal(
        hostId: String,
        agentId: String,
        objective: String,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64,
        criteria: [String],
        replaceExisting: Bool
    ) async {
        let trimmedObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedObjective.isEmpty, let core = session?.core else {
            showToast(OrbitL10n.tr("Enter a goal objective first"), style: .warning)
            return
        }
        let cleanVerify = verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedVerify = (cleanVerify?.isEmpty == false) ? cleanVerify : nil
        let cleanCriteria = criteria
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let req = StartGoalRunRequest(
            hostId: hostId,
            agentId: agentId,
            objective: trimmedObjective,
            criteria: cleanCriteria,
            verifyCommand: resolvedVerify,
            maxIterations: maxIterations > 0 ? maxIterations : nil,
            maxDurationSecs: maxDurationSecs > 0 ? maxDurationSecs : nil,
            replaceExisting: replaceExisting,
            dispatchInitialPrompt: true
        )
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.startGoal(req: req)
            }
            guard session != nil else { return }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            if let stage = stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Started autonomous goal"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func confirmPendingReplaceGoal(_ request: OrbitMacReplaceGoalRequest) async {
        composerParity.pendingReplaceGoalRequest = nil
        let draftKey = OrbitComposerDomainStore.draftKey(hostId: request.hostId, agentId: request.agentId)
        if let core = session?.core {
            composer.recordSubmittedPrompt("/goal \(request.newObjective)")
            if composer.activeDraftKey == draftKey {
                composerParity.activeSlashDirective = nil
            }
            composer.clearDraft(forKey: draftKey, core: core)
            publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
            clearRichAttachments(forDraftKey: draftKey)
            composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
        }
        await startAutonomousGoal(
            hostId: request.hostId,
            agentId: request.agentId,
            objective: request.newObjective,
            verifyCommand: request.verifyCommand,
            maxIterations: request.maxIterations,
            maxDurationSecs: request.maxDurationSecs,
            criteria: request.criteria,
            replaceExisting: true
        )
    }

    public func updateGoalSettings(
        hostId: String,
        goalId: String,
        objective: String,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64
    ) async {
        _ = await updateGoalSettings(
            hostId: hostId,
            goalId: goalId,
            objective: objective,
            criteria: nil,
            verifyCommand: verifyCommand,
            maxIterations: maxIterations,
            maxDurationSecs: maxDurationSecs
        )
    }

    @discardableResult
    public func updateGoalSettings(
        hostId: String,
        goalId: String,
        objective: String,
        criteria: [String]?,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64
    ) async -> Bool {
        let trimmedObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedObjective.isEmpty, let core = session?.core else {
            showToast(OrbitL10n.tr("Goal objective cannot be empty"), style: .warning)
            return false
        }
        let trimmedVerify = verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let clearVerify = trimmedVerify.isEmpty
        let resolvedVerify: String? = clearVerify ? nil : trimmedVerify
        let cleanCriteria = criteria?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let clampedIterations: UInt32? = maxIterations > 0 ? min(200, max(1, maxIterations)) : nil
        let clampedDuration: UInt64? = maxDurationSecs > 0 ? maxDurationSecs : nil

        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateGoalRun(
                    hostId: hostId,
                    goalId: goalId,
                    objective: trimmedObjective,
                    criteria: cleanCriteria,
                    verifyCommand: resolvedVerify,
                    clearVerifyCommand: clearVerify,
                    maxIterations: clampedIterations,
                    maxDurationSecs: clampedDuration
                )
            }
            guard session != nil else { return true }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Updated goal settings"), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func pauseOrResumeGoal(hostId: String, goalId: String, pause: Bool) async {
        guard let core = session?.core else { return }
        let action: FfiGoalControlAction = pause ? .pause : .resume
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: action)
            }
            guard session != nil else { return }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(
                pause ? OrbitL10n.tr("Paused autonomous goal") : OrbitL10n.tr("Resumed autonomous goal"),
                style: .info
            )
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func cancelGoal(hostId: String, goalId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: .cancel)
            }
            guard session != nil else { return }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Canceled autonomous goal"), style: .info)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func triggerGoalVerify(hostId: String, goalId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: .verifyNow)
            }
            guard session != nil else { return }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Running goal verification…"), style: .info)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: - ACP / Hermes Agent, Agent Profiles & Hero Launchpad Draft Controls

    public func selectComposerAcpAgent(_ acpAgentId: String?) {
        let trimmed = acpAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = (trimmed?.isEmpty == false) ? trimmed : nil

        if let scope = activeScope, let core = session?.core {
            guard let cleanId else { return }
            let targetModel = activeHostAcpAgents
                .first(where: { $0.spec.id == cleanId })?
                .availableModels
                .first(where: \.isDefault)?
                .id
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.switchAgentProvider(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        provider: .acp,
                        model: targetModel,
                        effort: nil,
                        acpAgentId: cleanId
                    )
                }
                guard let self, self.session != nil else { return }
                await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
            return
        }

        if let cleanId {
            draftProvider = .acp
            draftAcpAgentId = cleanId
            composerParity.draftProfileId = nil
            let matchedAgent = activeHostAcpAgents.first(where: { $0.spec.id == cleanId })
            if matchedAgent == nil {
                Task { @MainActor [weak self] in
                    await self?.refreshHostAcpAgents()
                }
            }
            let savedAcpModel = draftModelsByProvider[.acp]
            let defaultAcpModel = matchedAgent?.availableModels.first(where: \.isDefault)?.id
                ?? matchedAgent?.availableModels.first?.id
            draftModel = savedAcpModel ?? defaultAcpModel
            draftEffort = nil
            draftFastMode = false
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(providerChanged: true, modelChanged: true)
        } else {
            draftAcpAgentId = nil
            if draftProvider == .acp {
                let fallback = activeProviderCatalogs.first(where: { $0.provider != .acp })?.provider ?? .claudeCode
                draftProvider = fallback
                draftModel = draftModelsByProvider[fallback]
                draftEffort = draftEffortsByProvider[fallback]
                draftFastMode = draftFastModeByProvider[fallback] ?? false
            }
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(providerChanged: true)
        }
    }

    public func refreshHostAcpAgents(hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? activeComposerHostId else { return }
        let fetched: [FfiAcpAgentAvailability] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.refreshAcpAgents(hostId: hostId)
            return core.listAcpAgents(hostId: hostId)
        }
        guard session != nil else { return }
        if composerParity.acpAgentsByHost[hostId] != fetched {
            composerParity.acpAgentsByHost[hostId] = fetched
        }
    }

    public func selectComposerProfile(_ profileId: String?) {
        let trimmed = profileId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = (trimmed?.isEmpty == false) ? trimmed : nil
        composerParity.draftProfileId = cleanId

        guard let cleanId, activeAgent == nil else { return }
        guard let profile = activeHostProfiles.first(where: { $0.profileId == cleanId }) else {
            return
        }

        let prevEffort = draftEffort
        if let provider = profile.providerKind {
            draftProvider = provider
        }
        draftAcpAgentId = profile.acpAgentId
        if let model = profile.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            draftModel = model
            draftModelsByProvider[draftProvider] = model
        } else {
            draftModel = draftModelsByProvider[draftProvider]
        }
        if let rawEffort = profile.effort, let effort = Self.parseReasoningEffort(rawEffort) {
            draftEffort = effort
            draftEffortsByProvider[draftProvider] = effort
        } else {
            draftEffort = draftEffortsByProvider[draftProvider]
        }
        draftFastMode = profile.fastMode
        draftFastModeByProvider[draftProvider] = profile.fastMode
        if let mode = Self.parseSessionMode(profile.mode) {
            draftMode = OrbitMacComposerLogic.normalizePermissionMode(mode)
        }
        hasHydratedLiveDraftConfig = true
        syncDraftConfigToPeersAndPreferences(
            providerChanged: true,
            modelChanged: true,
            effortChanged: draftEffort != nil || draftEffort != prevEffort,
            fastModeChanged: true,
            modeChanged: true
        )
    }

    public func registerHostProfiles(_ profiles: [OrbitMacAgentProfileSummary], forHostId hostId: String) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        if composerParity.profilesByHost[cleanHost] != profiles {
            composerParity.profilesByHost[cleanHost] = profiles
        }
    }

    public func selectDraftProject(hostId: String, cwd: String) {
        let normalized = OrbitProjectMatcher.normalizeProjectPath(cwd)
        let nextCwd = normalized.isEmpty ? "~" : normalized
        composerParity.draftWorkspaceId = nil
        composerParity.draftWorktreeRepoPath = nil
        startNewSessionDraft(hostId: hostId, cwd: nextCwd)
        inspectDraftGitReposIfNeeded(hostId: hostId, path: nextCwd)
    }

    public func selectDraftHost(_ hostId: String, preserveDraftText: Bool = true) {
        guard !hostId.isEmpty else { return }
        let previousText = preserveDraftText && isDraftNewSession ? composer.text : ""
        let previousDirective = preserveDraftText && isDraftNewSession ? activeComposerSlashDirective : nil
        composerParity.draftWorkspaceId = nil
        composerParity.draftWorktreeRepoPath = nil
        composerParity.draftProfileId = nil

        let defaultCwd: String = {
            if let sidebar = fleet.sidebar {
                if let firstProject = sidebar.projects.first(where: { $0.hostId == hostId && !$0.isHomeWorkspace }) {
                    return firstProject.primaryCwd
                }
                if let firstLaunchpad = sidebar.launchpadProjects.first(where: { $0.hostId == hostId }) {
                    return firstLaunchpad.path
                }
            }
            return "~"
        }()

        startNewSessionDraft(
            hostId: hostId,
            cwd: defaultCwd,
            initialDraftText: (preserveDraftText && !previousText.isEmpty) ? previousText : nil,
            initialSlashDirective: preserveDraftText ? previousDirective : nil
        )
        inspectDraftGitReposIfNeeded(hostId: hostId, path: defaultCwd)

        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            guard let self, self.session != nil else { return }
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
        }
    }

    public func setDraftWorkspaceGroup(_ workspaceId: String?) {
        let trimmed = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        composerParity.draftWorkspaceId = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    public func setDraftWorktreeConfig(useWorktree: Bool, repoPath: String? = nil, branch: String = "") {
        composerParity.draftUseWorktreeOverride = useWorktree
        composerParity.draftWorktreeRepoPath = useWorktree ? repoPath : nil
        composerParity.draftWorktreeBranch = useWorktree ? branch : ""
    }

    public func inspectDraftGitReposIfNeeded(hostId: String, path: String, extraDirs: [String] = []) {
        let normPath = OrbitProjectMatcher.normalizeProjectPath(path)
        guard !hostId.isEmpty, !normPath.isEmpty, normPath != "~" else { return }
        let cacheKey = "\(hostId)::\(normPath)"
        if composerParity.gitReposCache[cacheKey] != nil
            || fleet.hostDetailsById[hostId]?.gitReposByCwd[normPath] != nil
            || composerParity.inFlightGitInspectionKeys.contains(cacheKey) {
            return
        }
        guard let core = session?.core else { return }
        let desktop = session?.desktop
        composerParity.inFlightGitInspectionKeys.insert(cacheKey)

        Task { @MainActor [weak self] in
            defer {
                self?.composerParity.inFlightGitInspectionKeys.remove(cacheKey)
            }
            let inspected: FfiGitReposInspection? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                if let desktop,
                   let json = try? desktop.inspectGitReposJson(hostId: hostId, path: normPath, extraDirs: extraDirs),
                   let data = json.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(DecodedGitReposInspectionView.self, from: data) {
                    return FfiGitReposInspection(
                        path: decoded.path,
                        isGitRepo: decoded.is_git_repo,
                        gitBranch: decoded.git_branch,
                        nestedGitRepos: decoded.nested_git_repos.map {
                            FfiNestedGitRepo(
                                path: $0.path,
                                relativePath: $0.relative_path,
                                name: $0.name,
                                gitBranch: $0.git_branch
                            )
                        }
                    )
                }
                if let cached = core.gitReposInspection(hostId: hostId, path: normPath) {
                    return cached
                }
                core.requestGitReposInspection(hostId: hostId, path: normPath, extraDirs: extraDirs)
                return nil
            }
            guard let self, let inspected, !Task.isCancelled else { return }
            self.composerParity.gitReposCache[cacheKey] = inspected
        }
    }

    // MARK: - Ranked Mentions & Managed Skills (Off-Main Rust FFI)

    public func fetchRankedMentions(query: String) async -> [FfiMentionCandidate] {
        guard let core = session?.core,
              let hostId = activeComposerHostId else { return [] }
        let desktop = session?.desktop
        let cwd = activeCwd
        let workspaceId = activeWorkspaceId ?? composerParity.draftWorkspaceId
        let activeAgentId = activeScope?.agentId
        let parsed = OrbitSymbolMentionsLogic.parseSymbolMentionQuery(query)
        let shouldSearchSymbols = parsed.symbolOnly || parsed.query.count >= 2

        let results: MentionSearchBatch =
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                let baseCandidates: [FfiMentionCandidate] = parsed.symbolOnly
                    ? []
                    : core.rankMentionCandidatesWithWorkspace(
                        hostId: hostId,
                        cwd: cwd,
                        query: query,
                        limit: 16,
                        workspaceId: workspaceId,
                        activeAgentId: activeAgentId
                    )

                var symbolCandidates: [FfiMentionCandidate] = []
                if shouldSearchSymbols, let desktop {
                    let payload: [String: Any] = [
                        "host_id": hostId,
                        "cwd": cwd,
                        "query": parsed.query,
                        "limit": parsed.symbolOnly ? 16 : 8,
                    ]
                    if let reqData = try? JSONSerialization.data(withJSONObject: payload),
                       let reqJson = String(data: reqData, encoding: .utf8),
                       let respJson = try? desktop.searchWorkspaceSymbolsJson(reqJson: reqJson),
                       let respData = respJson.data(using: .utf8),
                       let decoded = try? JSONDecoder().decode(DecodedWorkspaceSymbolsView.self, from: respData) {
                        symbolCandidates = decoded.symbols.enumerated().map { idx, sym in
                            let token = OrbitSymbolMentionsLogic.formatSymbolMentionToken(sym.name)
                            let location = "\(sym.path):L\(sym.start_line)"
                            let subtitle: String = {
                                if let container = sym.container, !container.isEmpty {
                                    return "\(container) · \(location)"
                                }
                                return location
                            }()
                            return FfiMentionCandidate(
                                key: "symbol:\(sym.path):\(sym.start_line):\(sym.name)",
                                kind: "code_symbol",
                                tokenLabel: token,
                                title: sym.name,
                                subtitle: subtitle,
                                filePath: sym.path,
                                gitStatus: sym.kind,
                                score: Int32(max(1, 200 - idx))
                            )
                        }
                    }
                }
                return MentionSearchBatch(base: baseCandidates, symbols: symbolCandidates)
            }

        guard !Task.isCancelled else { return [] }
        if parsed.symbolOnly {
            return Array(results.symbols.prefix(16))
        }
        var seen = Set<String>()
        var merged: [FfiMentionCandidate] = []
        let maxBase = results.symbols.isEmpty ? 16 : 8
        for item in results.base {
            if merged.count >= maxBase { break }
            if seen.insert(item.key).inserted {
                merged.append(item)
            }
        }
        for sym in results.symbols {
            if merged.count >= 16 { break }
            if seen.insert(sym.key).inserted {
                merged.append(sym)
            }
        }
        return merged
    }

    public func fetchManagedSkillsForSlash() async -> [OrbitSlashCommandItem] {
        guard let core = session?.core,
              let hostId = activeComposerHostId else { return [] }
        let cwd = activeCwd
        let scopeKey = "\(hostId)::\(cwd)"

        let records: [FfiManagedSkillRecord] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.listManagedSkills(hostId: hostId, cwd: cwd.isEmpty ? nil : cwd)) ?? []
        }
        guard !Task.isCancelled, session != nil else { return [] }
        if composerParity.managedSkillsByScopeKey[scopeKey] != records {
            composerParity.managedSkillsByScopeKey[scopeKey] = records
        }

        return records
            .filter(\.enabled)
            .map { skill in
                let cleanSlug = skill.slug.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
                var keywords = skill.triggers
                if !cleanSlug.isEmpty { keywords.append(cleanSlug) }
                if !label.isEmpty { keywords.append(label) }
                return OrbitSlashCommandItem(
                    id: skill.isCommand ? "cmd:\(cleanSlug)" : "skill:\(cleanSlug)",
                    command: "/\(cleanSlug)",
                    label: label.isEmpty ? cleanSlug : label,
                    description: skill.description,
                    iconKey: skill.isCommand ? "command" : "skill",
                    keywords: keywords
                )
            }
    }
}
