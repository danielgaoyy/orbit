import Foundation
import SwiftUI
import UIKit

// MARK: - Pairing, Projects, Directory Browser, Archive, Host Config & Local Vault Reset

extension OrbitIosStore {

    public func openSettings(initialSection: String? = nil) {
        pendingSettingsInitialSection = initialSection
        presentSheetSafely(.settings)
    }

    public func startNewSessionDraft(
        cwd: String? = nil,
        extraDirs: [String] = [],
        provider: FfiProviderKind? = nil,
        workspaceId: String? = nil,
        hostId: String? = nil
    ) {
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        let wasViewingAgent = selectedAgentId != nil
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
        postSwitchWorkTask?.cancel()
        postSwitchWorkTask = nil
        if let prevScope = agentStageScopeKey, !prevScope.isEmpty {
            stageState.cacheCurrentSession(scopeKey: prevScope, stageTurnLimit: stageTurnLimit)
        }
        let trimmedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let targetHost = trimmedHost, !targetHost.isEmpty, targetHost != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(targetHost, targetCwd: cwd, restoreDraft: false)
        }
        selectedAgentId = nil
        pendingRestoreAgentId = nil
        UserDefaults.standard.removeObject(forKey: Self.lastSelectedAgentIdDefaultsKey)
        agentStage = nil
        agentStageHostId = nil
        agentStageScopeKey = nil
        isStageHydrating = false
        activeStageLoadError = nil
        resetActiveSessionOccupancyState(clearInsights: false)
        activeWorkspaceFilePath = nil
        activeWorkspaceFileLine = nil
        activeWorkspaceFileEndLine = nil
        isDrawerOpen = false
        if isPadDiffInspectorVisible {
            isPadDiffInspectorVisible = false
        }
        if inlineSubagentInspectorTarget != nil {
            inlineSubagentInspectorTarget = nil
        }
        sidePanelScopeStore.setActiveScope(hostId: nil, agentId: nil)
        activeExtraDirs = extraDirs
        draftWorkspaceId = workspaceId
        draftWorktreeRepoPath = nil
        draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
        selectedMode = Self.sessionModeFromRaw(defaultPermissionModeRaw)
        if let provider = provider {
            selectedProvider = provider
            if let hostId = selectedHostId,
               let hostDefault = hostDefaultComposerSelections[hostId],
               hostDefault.provider == provider {
                applyModelSelection(provider: provider, modelId: hostDefault.modelId, effort: hostDefault.effort)
            } else if let saved = draftSelectionsByHostProvider[draftModelKey(for: provider)] {
                applyModelSelection(provider: provider, modelId: saved.modelId, effort: saved.effort)
            } else {
                hasSyncedLiveCatalogDefault = selectedHostDetail?.providerCatalogs.contains {
                    $0.provider == provider && !$0.models.isEmpty
                } ?? false
                syncDefaultModelAndEffort(for: provider)
            }
        } else if let hostId = selectedHostId, let hostDefault = hostDefaultComposerSelections[hostId] {
            selectedProvider = hostDefault.provider
            if let savedModel = hostDefault.modelId {
                applyModelSelection(provider: hostDefault.provider, modelId: savedModel, effort: hostDefault.effort)
            } else {
                hasSyncedLiveCatalogDefault = selectedHostDetail?.providerCatalogs.contains {
                    $0.provider == hostDefault.provider && !$0.models.isEmpty
                } ?? false
                syncDefaultModelAndEffort(for: hostDefault.provider)
                if let eff = hostDefault.effort {
                    selectedEffort = eff
                }
            }
        } else if wasViewingAgent {
            if let saved = draftSelectionsByHostProvider[draftModelKey(for: selectedProvider)] {
                applyModelSelection(provider: selectedProvider, modelId: saved.modelId, effort: saved.effort)
            } else {
                hasUserCustomizedDraftModel = false
                hasSyncedLiveCatalogDefault = selectedHostDetail?.providerCatalogs.contains {
                    $0.provider == selectedProvider && !$0.models.isEmpty
                } ?? false
                syncDefaultModelAndEffort(for: selectedProvider)
            }
        }
        activeComposerScopeKey = ""
        if let cwd = cwd, !cwd.isEmpty {
            updateActiveWorkspaceCwd(cwd)
        } else if let hid = selectedHostId, !activeCwd.isEmpty, activeCwd != "~", let core {
            let cwdSnapshot = activeCwd
            let dirsSnapshot = activeExtraDirs
            coreWriteQueue.async {
                core.requestGitReposInspection(hostId: hid, path: cwdSnapshot, extraDirs: dirsSnapshot)
            }
        }
        restoreComposerDraftForCurrentScope()
        hydrateRemoteSyncedComposerDraft(hostId: selectedHostId, agentId: nil)
        refreshSidebar()
        hapticLight()
    }

    public func archiveSession(_ agentId: String, hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId else { return }
        if let scope = OrbitAgentLogic.stageScopeKey(hostId: hid, agentId: agentId) {
            stageState.evictCachedSession(scopeKey: scope)
        }
        let title = detail(forHostId: hid)?.agents.first(where: { $0.agentId == agentId })?.title
            ?? activeAgent?.title
            ?? "Conversation"
        if let core {
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.archiveAgent(hostId: hid, agentId: agentId)
                }
            }
        }
        if selectedAgentId == agentId && hid == selectedHostId {
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
            selectedAgentId = nil
            UserDefaults.standard.removeObject(forKey: Self.lastSelectedAgentIdDefaultsKey)
            agentStage = nil
            agentStageHostId = nil
            agentStageScopeKey = nil
            activeStageLoadError = nil
            isStageHydrating = false
            activeWorkspaceFilePath = nil
            isPadDiffInspectorVisible = false
            inlineSubagentInspectorTarget = nil
            sidePanelScopeStore.setActiveScope(hostId: nil, agentId: nil)
            resetActiveSessionOccupancyState(clearInsights: true)
            restoreComposerDraftForCurrentScope()
        }
        pendingArchiveUndoDismissTask?.cancel()
        pendingArchiveUndo = OrbitPendingArchiveUndo(hostId: hid, agentId: agentId, title: title)
        pendingArchiveUndoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            self?.pendingArchiveUndo = nil
        }
        reloadHostDetail(hid)
        refreshSidebar()
        hapticLight()
        showToast(OrbitL10n.tr("Session archived"))
    }

    public func undoPendingArchive() {
        guard let undo = pendingArchiveUndo else { return }
        pendingArchiveUndoDismissTask?.cancel()
        pendingArchiveUndoDismissTask = nil
        pendingArchiveUndo = nil
        let managedSuffix = "::managed::\(undo.agentId)"
        let beforeCount = archivedSubagentKeys.count
        archivedSubagentKeys = archivedSubagentKeys.filter { !$0.hasSuffix(managedSuffix) }
        if archivedSubagentKeys.count != beforeCount {
            UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
        }
        if let core {
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.unarchiveAgent(hostId: undo.hostId, agentId: undo.agentId)
                }
                guard let self, self.core === core else { return }
                self.reloadHostDetail(undo.hostId)
                self.refreshSidebar()
            }
        }
        hapticSuccess()
        showToast(OrbitL10n.fmt("Restored %@", undo.title))
    }

    public func dismissArchiveUndo() {
        pendingArchiveUndoDismissTask?.cancel()
        pendingArchiveUndoDismissTask = nil
        pendingArchiveUndo = nil
    }

    public func addProjectDirectory(hostId: String? = nil, name: String? = nil, path: String) {
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty, !cleanPath.isEmpty else { return }
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = OrbitPathLogic.basename(cleanPath)
        let cleanName = trimmed.isEmpty ? (base.isEmpty ? cleanPath : base) : trimmed
        mutateProject(successMessage: OrbitL10n.fmt("Added project %@", cleanName)) { core in
            _ = try core.upsertProject(projectId: nil, hostId: hid, name: cleanName, directories: [cleanPath])
        }
    }

    public func renameProject(projectId: String, newName: String, hostId: String? = nil) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let project = projects.first(where: {
            $0.projectId == projectId && (hostId == nil || $0.hostId == hostId)
        }) else { return }
        mutateProject(successMessage: OrbitL10n.fmt("Renamed project to %@", clean)) { core in
            _ = try core.upsertProject(
                projectId: project.projectId, hostId: project.hostId, name: clean, directories: project.directories
            )
        }
    }

    public func deleteProject(_ projectId: String, hostId: String? = nil) {
        removeProject(projectId, hostId: hostId, message: OrbitL10n.tr("Removed project"))
    }

    func mutateProject(
        successMessage: String?, operation: @escaping @Sendable (OrbitMobileCore) throws -> Void
    ) {
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            let result = Result { try operation(core) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                switch result {
                case .success:
                    self.reloadFleet()
                    self.hapticSuccess()
                    if let successMessage { self.showToast(successMessage) }
                case let .failure(error):
                    self.lastError = OrbitErrorFormatter.humanize(error)
                    self.hapticWarning()
                }
            }
        }
    }

    public func copyPromptText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied prompt"))
    }

    public func copyThreadTranscript(hostId: String? = nil, agentId: String? = nil) {
        guard let hid = hostId ?? selectedHostId,
              let aid = agentId ?? selectedAgentId else { return }
        let capturedStage = hid == agentStageHostId && aid == agentStage?.agent?.agentId
            && !stageState.effectiveHasOlderHistory ? agentStage : nil
        let core = self.core
        Task { @MainActor [weak self] in
            guard let self else { return }
            let body: String = await self.runOnCoreRpcQueue(lane: .utility) {
                guard let stage = capturedStage ?? core?.agentStage(hostId: hid, agentId: aid) else { return "" }
                var sections: [String] = []
                for turn in stage.turns {
                    if case let .userPrompt(_, _, text, displayText, slashDirective, _, _, _, _)? = turn.userPrompt {
                        let t = OrbitAgentLogic.resolvedUserPromptText(
                            displayText: displayText,
                            slashDirective: slashDirective,
                            rawText: text
                        )
                        if !t.isEmpty {
                            sections.append("## User\n\(t)")
                        }
                    }
                    if case let .assistantMessage(_, _, text, _, _, _)? = (turn.terminalReply ?? turn.lastAssistantReply) {
                        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty {
                            sections.append("## Assistant\n\(t)")
                        }
                    }
                }
                return sections.joined(separator: "\n\n---\n\n")
            }
            guard self.core === core else { return }
            guard !body.isEmpty else {
                self.showToast(OrbitL10n.tr("No transcript content yet"))
                return
            }
            UIPasteboard.general.string = body
            self.refreshPasteboardAvailability()
            self.hapticLight()
            self.showToast(OrbitL10n.tr("Copied thread transcript"))
        }
    }

    public var allArchivedAgentsAcrossHosts: [(host: FfiHostCard, agent: FfiAgentCard)] {
        var collected: [(host: FfiHostCard, agent: FfiAgentCard)] = []
        for host in hosts {
            let detail = detail(forHostId: host.hostId)
            for agent in detail?.archivedAgents ?? [] {
                collected.append((host: host, agent: agent))
            }
        }
        return collected.sorted { lhs, rhs in
            let lTime = lhs.agent.archivedAtRfc3339 ?? lhs.agent.updatedAtRfc3339
            let rTime = rhs.agent.archivedAtRfc3339 ?? rhs.agent.updatedAtRfc3339
            return lTime > rTime
        }
    }

    public var archivedAgentsCount: Int {
        hosts.reduce(0) { $0 + (detail(forHostId: $1.hostId)?.archivedAgents.count ?? 0) }
    }

    public func emptyArchive(hostId: String? = nil) {
        let targets: [(hostId: String, agentId: String)] = allArchivedAgentsAcrossHosts.compactMap { item in
            if let hostId, item.host.hostId != hostId { return nil }
            return (item.host.hostId, item.agent.agentId)
        }
        deleteArchivedAgentsBatch(targets)
    }

    public func deleteArchivedAgentsBatch(_ targets: [(hostId: String, agentId: String)]) {
        guard let core, !targets.isEmpty else { return }
        var seen: Set<String> = []
        var uniqueTargets: [(hostId: String, agentId: String)] = []
        uniqueTargets.reserveCapacity(targets.count)
        for target in targets {
            let key = "\(target.hostId)::\(target.agentId)"
            if seen.insert(key).inserted {
                uniqueTargets.append(target)
            }
        }
        guard !uniqueTargets.isEmpty else { return }

        for target in uniqueTargets {
            if let scope = OrbitAgentLogic.stageScopeKey(hostId: target.hostId, agentId: target.agentId) {
                stageState.evictCachedSession(scopeKey: scope)
            }
            if selectedAgentId == target.agentId && selectedHostId == target.hostId {
                selectedAgentId = nil
                agentStage = nil
                agentStageHostId = nil
                agentStageScopeKey = nil
            }
        }

        let affectedHostIds = Array(Set(uniqueTargets.map(\.hostId)))
        let count = uniqueTargets.count
        coreWriteQueue.async { [weak self] in
            for target in uniqueTargets {
                core.deleteAgent(hostId: target.hostId, agentId: target.agentId)
            }
            Task { @MainActor [weak self] in
                guard let self, self.core === core else { return }
                for hid in affectedHostIds {
                    self.reloadHostDetail(hid)
                }
                self.refreshSidebar()
            }
        }
        hapticMedium()
        showToast(OrbitL10n.fmt(
            count == 1 ? "Emptied %d archived conversation" : "Emptied %d archived conversations",
            count
        ))
    }

    public func refreshAllHostsForArchived() {
        reloadFleet()
        for host in hosts {
            reloadHostDetail(host.hostId)
        }
        refreshSidebar()
    }

    // MARK: - Projects & Remote Directory Browser

    public func openDirectoryBrowser(initialPath: String? = nil, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : (selectedHostId ?? hosts.first?.hostId)
        guard let hid = resolvedHost else {
            presentSheetSafely(.qrPair)
            return
        }
        directoryBrowserHostId = hid
        let target: String?
        if let initialPath, !initialPath.isEmpty {
            target = initialPath == "~" ? nil : initialPath
        } else if hid == selectedHostId {
            target = activeCwd == "~" ? nil : activeCwd
        } else {
            target = nil
        }
        directoryBrowserInitialPath = target
        if let core {
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.listDirectory(hostId: hid, path: target)
                }
            }
        }
        reloadHostDetail(hid)
        presentSheetSafely(.directoryBrowser)
    }

    public func listRemoteDirectory(_ path: String?, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : (directoryBrowserHostId ?? selectedHostId)
        guard let hid = resolvedHost, let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.listDirectory(hostId: hid, path: path)
            }
        }
    }

    public func listRemoteDirectoryConfirmed(
        _ path: String?, hostId: String? = nil
    ) async -> OrbitScopedRpcOutcome<FfiDirectoryListing> {
        let scope = captureHostScope(hostId: hostId)
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listDirectoryConfirmed(hostId: hid, path: path)
        }
        if case .success = outcome, let scope, isScopeCurrent(scope) {
            reloadHostDetail(scope.hostId)
        }
        return outcome
    }

    public func pinProject(name: String, directories: [String], hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty, !directories.isEmpty else { return }
        mutateProject(successMessage: OrbitL10n.fmt("Pinned %@", name)) { core in
            _ = try core.upsertProject(projectId: nil, hostId: hid, name: name, directories: directories)
        }
    }

    public func unpinProject(_ projectId: String, hostId: String? = nil) {
        removeProject(projectId, hostId: hostId, message: nil)
    }

    func removeProject(_ projectId: String, hostId: String?, message: String?) {
        guard projects.contains(where: {
            $0.projectId == projectId && (hostId == nil || $0.hostId == hostId)
        }) else { return }
        mutateProject(successMessage: message) { core in
            try core.removeProject(projectId: projectId)
        }
    }

    func clearWorkspaceFilesSelection() {
        workspaceFileLoadEpoch &+= 1
        if workspaceFilesScopeKey != nil { workspaceFilesScopeKey = nil }
        if !workspaceFilesList.isEmpty { workspaceFilesList = [] }
        if activeWorkspaceFilePath != nil { activeWorkspaceFilePath = nil }
        if activeWorkspaceFileLine != nil { activeWorkspaceFileLine = nil }
        if activeWorkspaceFileEndLine != nil { activeWorkspaceFileEndLine = nil }
        if workspaceFileLoadingPath != nil { workspaceFileLoadingPath = nil }
        if workspaceFileError != nil { workspaceFileError = nil }
    }

    func applyWorkspaceFiles(_ paths: [String], hostId: String, cwd: String) {
        let scopeKey = OrbitPathLogic.workspaceScopeKey(hostId: hostId, cwd: cwd)
        if workspaceFilesList != paths { workspaceFilesList = paths }
        if workspaceFilesScopeKey != scopeKey { workspaceFilesScopeKey = scopeKey }
    }

    public func refreshWorkspaceFiles() {
        guard let hid = selectedHostId, let core else { return }
        let cwd = activeCwd
        isWorkspaceFilesStale = false
        coreReadQueue.async { [weak self] in
            core.fetchWorkspaceFiles(hostId: hid, cwd: cwd)
            let nextFiles = core.workspaceFiles(hostId: hid, cwd: cwd)
            Task { @MainActor [weak self] in
                guard let self, self.core === core, self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                self.applyWorkspaceFiles(nextFiles, hostId: hid, cwd: cwd)
            }
        }
    }

    // MARK: - Pairing & Host Config

    @discardableResult
    public func pairHost(uri: String) -> Bool {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard core != nil else {
            pendingLaunchPairUri = trimmed
            return true
        }
        pairHostAsync(uri: trimmed, onResult: { [weak self] ok, err in
            guard let self else { return }
            if ok {
                if self.activeSheet == .qrPair {
                    self.activeSheet = nil
                }
            } else if let err {
                self.lastError = err
                self.showToast(err, isWarning: true)
            }
        })
        return true
    }

    public func pairHostAsync(
        uri: String,
        onComplete: ((Bool) -> Void)? = nil,
        onResult: ((Bool, String?) -> Void)? = nil
    ) {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onComplete?(false)
            onResult?(false, nil)
            return
        }
        guard let core else {
            pendingLaunchPairUri = trimmed
            onComplete?(true)
            onResult?(true, nil)
            return
        }
        Task { @MainActor [weak self] in
            do {
                let card: FfiHostCard = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.pairHost(pairingUri: trimmed)
                }
                guard let self, self.core === core else {
                    onComplete?(false)
                    onResult?(false, nil)
                    return
                }
                self.lastError = nil
                self.hapticSuccess()
                self.reloadFleet()
                self.selectHost(card.hostId)
                self.showToast(OrbitL10n.fmt("Connected to %@", card.displayName))
                onComplete?(true)
                onResult?(true, nil)
            } catch {
                let msg = OrbitErrorFormatter.humanize(error)
                if let self, self.core === core {
                    if onResult == nil {
                        self.lastError = msg
                    }
                    self.hapticWarning()
                }
                onComplete?(false)
                onResult?(false, msg)
            }
        }
    }

    @discardableResult
    public func connectLocalSimulatorHost() -> Bool {
        if let uri = localDaemonUri, !uri.isEmpty {
            return pairHost(uri: uri)
        }
        guard core != nil else {
            lastError = OrbitL10n.tr("No local Orbit daemon detected on this host.")
            return false
        }
        Task { @MainActor [weak self] in
            _ = await self?.connectLocalSimulatorHostAsync()
        }
        return true
    }

    @discardableResult
    public func connectLocalSimulatorHostAsync() async -> Bool {
        if let cached = localDaemonUri, !cached.isEmpty {
            return pairHost(uri: cached)
        }
        guard let core else {
            lastError = OrbitL10n.tr("No local Orbit daemon detected on this host.")
            return false
        }
        let discovered: String? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.discoverLocalDaemonUri()
        }
        guard self.core === core else { return false }
        if let uri = discovered, !uri.isEmpty {
            localDaemonUri = uri
            return pairHost(uri: uri)
        }
        lastError = OrbitL10n.tr("No local Orbit daemon detected on this host.")
        return false
    }

    public func saveHostConfig(
        hostId: String,
        customName: String?,
        routeMode: FfiHostRouteMode,
        customDirectEndpoint: String?,
        relayUrl: String?
    ) {
        let targetHost = hosts.first(where: { $0.hostId == hostId })
        let nextCustomName = customName.map { OrbitAgentLogic.hostConfigFieldValue(edited: $0, original: targetHost?.customName) } ?? nil
        let nextDirectEndpoint = customDirectEndpoint.map { OrbitAgentLogic.hostConfigFieldValue(edited: $0, original: targetHost?.customDirectEndpoint) } ?? nil
        let nextRelayUrl = relayUrl.map { OrbitAgentLogic.hostConfigFieldValue(edited: $0, original: targetHost?.relayUrl) } ?? nil
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            do {
                _ = try core.updateHostConfig(
                    hostId: hostId,
                    customName: nextCustomName,
                    routeMode: routeMode,
                    sshAlias: targetHost?.sshAlias,
                    remoteDaemonPort: targetHost?.remoteDaemonPort,
                    customDirectEndpoint: nextDirectEndpoint,
                    relayUrl: nextRelayUrl,
                    reconnect: true
                )
                Task { @MainActor [weak self] in
                    guard let self, self.core === core else { return }
                    self.lastError = nil
                    self.reloadFleet()
                    if hostId == self.selectedHostId {
                        self.reloadHostDetail(hostId)
                    }
                    self.hapticSuccess()
                    self.showToast(OrbitL10n.tr("Updated host route settings"))
                }
            } catch {
                let msg = OrbitErrorFormatter.humanize(error)
                Task { @MainActor [weak self] in
                    guard let self, self.core === core else { return }
                    self.lastError = msg
                    self.hapticWarning()
                }
            }
        }
    }

    public func applyRelayToFleet(_ rawRelayUrl: String) {
        guard let core = self.core else { return }
        let trimmed = rawRelayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let count = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.applyRelayToFleet(rawRelayUrl: trimmed)
                }
                guard self.core === core else { return }
                self.lastError = nil
                self.reloadFleet()
                self.hapticSuccess()
                self.showToast(OrbitL10n.fmt(count == 1 ? "Shared relay across %d host" : "Shared relay across %d hosts", count))
            } catch {
                guard self.core === core else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
                self.hapticWarning()
            }
        }
    }

    public func removeHost(_ hostId: String) {
        guard let core else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.removeHost(hostId: hostId)
                }
                guard let self, self.core === core else { return }
                self.purgeHostCaches(hostId)
                self.reloadFleet()
                self.hapticMedium()
                self.showToast(OrbitL10n.tr("Removed host"))
            } catch {
                guard let self, self.core === core else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
                self.hapticWarning()
            }
        }
    }

    func refreshCachedActiveScheduleCount() {
        let count = hosts.reduce(0) { $0 + (activeScheduleCountsByHostId[$1.hostId] ?? 0) }
        if cachedActiveScheduleCount != count { cachedActiveScheduleCount = count }
    }

    func purgeHostCaches(_ hostId: String) {
        if selectedHostId == hostId {
            resetSelectedHostTransientProjections()
        }
        let schedulePrefix = "\(hostId)\u{1F}"
        let filteredSchedules = scheduleRunsCache.filter {
            !$0.key.hasPrefix(schedulePrefix)
        }
        if scheduleRunsCache != filteredSchedules {
            scheduleRunsCache = filteredSchedules
        }
        stageState.evictCachedSessions(hostId: hostId)
        onlineDraftSyncHostIds.remove(hostId)
        remoteSyncedComposerScopesByHost.removeValue(forKey: hostId)
        remoteDraftLatestSnapshotSeqByHost.removeValue(forKey: hostId)
        let hostPrefix = "\(hostId)::"
        remoteDraftLatestSeqByScope = remoteDraftLatestSeqByScope.filter { !$0.key.hasPrefix(hostPrefix) }
        locallyEditedComposerWireScopes = locallyEditedComposerWireScopes.filter { !$0.hasPrefix(hostPrefix) }
        maxSeenUserPromptSeqByAgentKey = maxSeenUserPromptSeqByAgentKey.filter { !$0.key.hasPrefix(hostPrefix) }
        seenServerQueueIdsByAgentKey = seenServerQueueIdsByAgentKey.filter { !$0.key.hasPrefix(hostPrefix) }
        hostDetailFetchEpochs[hostId, default: 0] &+= 1
        hostDetailsByHostId.removeValue(forKey: hostId)
        if activeScheduleCountsByHostId.removeValue(forKey: hostId) != nil {
            refreshCachedActiveScheduleCount()
        }
        pendingHostDetailRefreshIds.remove(hostId)
        openProviderTimelineByHost.removeValue(forKey: hostId)
        dirtyProviderTimelines = dirtyProviderTimelines.filter { $0.hostId != hostId }
        for key in Array(providerTimelineTasks.keys) where key.hostId == hostId {
            providerTimelineTasks.removeValue(forKey: key)?.cancel()
        }
        let providerKeys = providerTimelineRecency.filter { $0.hostId == hostId }
        providerTimelineRecency.removeAll { $0.hostId == hostId }
        var timelines = subagentTimelinesCache
        for key in providerKeys {
            timelines.removeValue(forKey: key.storageKey)
            providerTimelineReadAt.removeValue(forKey: key)
        }
        if subagentTimelinesCache != timelines { subagentTimelinesCache = timelines }
        workspaceEventReads = workspaceEventReads.filter { $0.key.hostId != hostId }
        workspaceEventReadAt = workspaceEventReadAt.filter { $0.key.hostId != hostId }
        workspaceEventRecency.removeAll { $0.hostId == hostId }
        workspaceConflictCounts = workspaceConflictCounts.filter { $0.key.hostId != hostId }
        inflightWorkspaceBoardKeys = inflightWorkspaceBoardKeys.filter { $0.hostId != hostId }
        absentWorkspaceBoardKeys = absentWorkspaceBoardKeys.filter { $0.hostId != hostId }
        inflightScheduleRunKeys = inflightScheduleRunKeys.filter { !$0.hasPrefix("\(hostId)\u{1F}") }
        let boards = workspaceBoardsCache.filter { $0.key.hostId != hostId }
        if workspaceBoardsCache != boards { workspaceBoardsCache = boards }
        let events = workspaceEventsCache.filter { $0.key.hostId != hostId }
        if workspaceEventsCache != events { workspaceEventsCache = events }
        if hostDefaultComposerSelections.removeValue(forKey: hostId) != nil {
            persistHostDefaultComposerSelections()
        }
        let prefix = "\(hostId)::"
        gitDiffRecency.removeAll { $0.hasPrefix(prefix) }
        let staged = gitStagedDiffCache.filter { !$0.key.hasPrefix(prefix) }
        let unstaged = gitUnstagedDiffCache.filter { !$0.key.hasPrefix(prefix) }
        if gitStagedDiffCache != staged { gitStagedDiffCache = staged }
        if gitUnstagedDiffCache != unstaged { gitUnstagedDiffCache = unstaged }
        if gitReview?.hostId == hostId {
            gitFetchEpoch &+= 1
            gitReview = nil
        }
        if pendingTerminalDeltaHostId == hostId { pendingTerminalDeltaHostId = nil }
        terminalState.purge(hostId: hostId)
        OrbitBoardDraftStore.shared.purgeHost(hostId)
        OrbitPtyDraftStore.shared.purgeHost(hostId)
        backgroundDecisionCache = backgroundDecisionCache.filter { $0.key.hostId != hostId }
        sideQuestionHydrationTokens = sideQuestionHydrationTokens.filter { !$0.key.hasPrefix(prefix) }
        for key in Array(sideQuestionsByScope.keys) where key.hasPrefix(prefix) {
            for entry in sideQuestionsByScope.removeValue(forKey: key) ?? [] {
                activeSideQuestionListeners.removeValue(forKey: entry.id)
                activeSideQuestionRequestIds.remove(entry.requestId)
            }
        }
        for key in Array(sideQuestionDraftsByScope.keys) where key.hasPrefix(prefix) {
            sideQuestionDraftsByScope.removeValue(forKey: key)
        }
    }

    public func refreshProviderModels(force: Bool = true) {
        guard let core, let hid = selectedHostId else { return }
        coreWriteQueue.async {
            core.refreshProviderModels(hostId: hid, forceRefresh: force)
        }
    }

    public func refreshQuotas() {
        guard let core, let hid = selectedHostId else { return }
        coreWriteQueue.async {
            core.refreshQuotas(hostId: hid)
        }
        refreshUsageInsights()
    }

    // MARK: - Local Vault Reset

    public func resetLocalVaultAndReinitialize() {
        guard isCoreReady, !isResettingLocalVault else { return }
        isResettingLocalVault = true
        isCoreReady = false
        if composerState.isAutocompleteActive { composerState.isAutocompleteActive = false }
        pendingDraftPersistWorkItem?.cancel()
        pendingDraftPersistWorkItem = nil
        listenerBridge = nil
        core = nil
        for host in hosts { purgeHostCaches(host.hostId) }
        resetSelectedHostTransientProjections()
        hosts = []
        projects = []
        projectOrder = []
        selectedHostId = nil
        selectedAgentId = nil
        pendingRestoreAgentId = nil
        directoryBrowserHostId = nil
        directoryBrowserInitialPath = nil
        agentStage = nil
        agentStageHostId = nil
        agentStageScopeKey = nil
        stageState.clearSessionCache()
        sidebarView = nil
        projectReorderRollback = nil
        projectReorderGeneration &+= 1
        currentHostDetail = nil
        hostDetailsByHostId = [:]
        activeScheduleCountsByHostId = [:]
        sidebarAppliedQuery = ""
        composerDraftsByScope = [:]
        activeComposerScopeKey = ""
        composerState.resetForVaultClear()
        queuedPromptsByAgent = [:]
        lastKnownRunningByAgentKey = [:]
        isGitRepoCache = [:]
        gitReposInspectionCache = [:]
        inflightGitReposInspectionKeys.removeAll()
        workspaceFileCache = [:]
        workspaceFileCacheOrder = []
        workspaceFilesList = []
        activeExtraDirs = []
        dismissedPlanVersionBySession = [:]
        observedLivePlanSessions = []
        lastMarkedSeenSeqByAgent = [:]
        UserDefaults.standard.removeObject(forKey: Self.lastSelectedHostIdDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.lastSelectedAgentIdDefaultsKey)
        scheduleSidebarProjection()

        OrbitCoreExecutor.shared.cancelQueued(on: .utility)
        OrbitCoreExecutor.shared.cancelQueued(on: .userInitiated)
        OrbitCoreExecutor.shared.cancelQueued(on: .localStore)
        OrbitCoreExecutor.shared.cancelQueued(on: .userInteractive)

        let readQueue = coreReadQueue
        let stageQueue = stageReadQueue
        let sidebarQueue = sidebarReadQueue
        let draftQueue = draftPersistQueue
        let sqliteDraftQueue = localComposerDraftIOQueue
        let rpcQueue = coreRpcQueue
        coreWriteQueue.async { [weak self] in
            rpcQueue.sync(flags: .barrier) {}
            readQueue.sync {}
            stageQueue.sync {}
            sidebarQueue.sync {}
            draftQueue.sync {}
            sqliteDraftQueue.sync {}
            let result = Result { try Self.reinitializeLocalVault() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isResettingLocalVault = false
                self.isCoreReady = true
                switch result {
                case let .success((instance, source)):
                    self.masterKeySource = source
                    self.core = instance
                    OrbitPromptImageCache.shared.activeHostId = self.selectedHostId ?? ""
                    OrbitPromptImageCache.shared.configureMediaUrlResolver { [weak core = instance] hostId, cwd, path in
                        guard let core else { return nil }
                        guard let resolved = try? core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: path),
                              let url = URL(string: resolved.url) else {
                            return nil
                        }
                        return url
                    }
                    OrbitPromptImageCache.shared.configureFallbackFileReader { [weak self] hostId, cwd, path in
                        guard let store = self else { return nil }
                        let outcome = await store.readWorkspaceFileChunk(hostId: hostId, cwd: cwd, path: path)
                        return outcome.value
                    }
                    let bridge = WeakMobileListenerBridge(owner: self)
                    self.listenerBridge = bridge
                    self.coreWriteQueue.async { instance.subscribeThrottled(listener: bridge, intervalMs: 40) }
                    self.lastError = nil
                    self.reloadFleet()
                    self.refreshSidebar()
                    self.showToast(OrbitL10n.tr("Reset Local Store"))
                case let .failure(error):
                    self.lastError = OrbitErrorFormatter.humanize(error)
                }
            }
        }
    }

    private nonisolated static func reinitializeLocalVault() throws -> (OrbitMobileCore, OrbitKeychain.MasterKeySource) {
        let files = FileManager.default
        guard let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        let orbitDirectory = support.appendingPathComponent("Orbit", isDirectory: true)
        if files.fileExists(atPath: orbitDirectory.path) {
            for url in try files.contentsOfDirectory(at: orbitDirectory, includingPropertiesForKeys: nil)
                where url.lastPathComponent.hasPrefix("orbit_ios_")
                    || url.lastPathComponent == ".orbit_master_key.bin"
                    || url.lastPathComponent == "composer_drafts.json" {
                try files.removeItem(at: url)
            }
        }
        let dbURL = try OrbitStorageProtection.prepareProtectedDatabaseURL(in: support)
        let key = try OrbitKeychain.shared.loadOrCreateMasterKey(fallbackDirectory: dbURL.deletingLastPathComponent())
        let instance = try OrbitMobileCore.newWithMasterKey(dbPath: dbURL.path, masterKeyBytes: key.key)
        return (instance, key.source)
    }
}
