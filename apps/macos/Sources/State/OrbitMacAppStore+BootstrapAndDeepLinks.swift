import Foundation

// MARK: - Bootstrap, Memory Pressure, Shutdown, Initial Selection, Toasts & Deep Links

extension OrbitMacAppStore {
    public func bootstrap() async {
        guard bootState == .idle || {
            if case .failed = bootState { return true }
            return false
        }() else { return }

        bootState = .booting
        lastActionError = nil

        let orbitHome = Self.resolveOrbitHomeDirectory()
        let productionDbURL = orbitHome.appendingPathComponent("macos-client.sqlite")
        let legacySeedURL = orbitHome.appendingPathComponent("desktop-client.sqlite")

        do {
            let opened = try await openCoreWithPolicy(
                productionDbURL: productionDbURL,
                legacySeedURL: legacySeedURL,
                orbitHome: orbitHome
            )
            self.session = opened.session
            self.activeDbURL = opened.session.dbURL
            self.masterKeySource = opened.session.masterKeySource
            self.isUsingIsolatedDevDatabase = opened.isIsolatedDev

            let bridge = OrbitCoreEventBridge { [weak self] batch in
                self?.enqueueInvalidationBatch(batch)
            }
            self.eventBridge = bridge

            let core = opened.session.core
            await seedLocalUiPreferencesIfUnset(core: core)
            _ = await hydrateSidebarUiPreferences(core: core)

            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.subscribeThrottled(listener: bridge, intervalMs: 32)
            }

            bootState = .ready
            installMemoryPressureMonitorIfNeeded()
            startIdleMemoryMaintenanceLoopIfNeeded()
            let bootGeneration = sessionGeneration

            let slashCommandsTask = Task { @MainActor () -> [FfiSlashCommand] in
                await OrbitCoreExecutor.shared.run(lane: .utility) {
                    let descriptors = core.querySlashCommands(
                        req: FfiCommandCatalogQuery(platform: .desktop)
                    )
                    if descriptors.isEmpty {
                        return core.slashCommands(platform: .desktop, query: nil)
                    }
                    return descriptors.map { d in
                        FfiSlashCommand(
                            id: d.id,
                            command: d.command,
                            label: d.label,
                            description: d.description,
                            shortcutKey: d.shortcutKey,
                            iconKey: d.iconKey,
                            keywords: d.keywords + d.aliases,
                            desktopOnly: false
                        )
                    }
                }
            }

            let desktop = opened.session.desktop
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.connectAllHosts()
                // Unified non-blocking local daemon bootstrap: stages bundled runtime if needed,
                // attaches with 0ms restart if already healthy, or starts `orbit daemon up`
                // while honoring user opt-out if the local host was explicitly removed.
                try? desktop.ensureLocalDaemonReady(forceRetry: false)
            }
            guard self.session != nil, self.sessionGeneration == bootGeneration else {
                slashCommandsTask.cancel()
                return
            }
            let loadedSlashCommands = await slashCommandsTask.value
            guard self.session != nil, self.sessionGeneration == bootGeneration else { return }
            if self.slashCommands != loadedSlashCommands {
                self.slashCommands = loadedSlashCommands
                self.slashCommandsVersion &+= 1
            }
            await refreshFleetAndActiveStage()
            guard self.session != nil, self.sessionGeneration == bootGeneration else { return }

            if let queuedLink = pendingDeepLinkURL {
                pendingDeepLinkURL = nil
                handleDeepLink(queuedLink)
            } else {
                autoSelectInitialSessionIfNeeded()
            }
            hasCompletedInitialBootstrap = true
            scheduleInitialSidebarPrewarm()
        } catch {
            bootState = .failed(error.localizedDescription)
        }
    }

    private func openCoreWithPolicy(
        productionDbURL: URL,
        legacySeedURL: URL,
        orbitHome: URL
    ) async throws -> (session: OrbitDesktopCoreSession, isIsolatedDev: Bool) {
        let seedURL = FileManager.default.fileExists(atPath: legacySeedURL.path) ? legacySeedURL : nil
        do {
            let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                dbURL: productionDbURL,
                legacySeedURL: seedURL,
                keychain: OrbitKeychain(service: "dev.orbit.desktop.security", policy: .macOSDefault)
            )
            return (opened, false)
        } catch let OrbitDesktopBootstrapError.keychainFailure(detail) {
            if detail.contains("-34018") {
                #if DEBUG
                let devDbURL = orbitHome.appendingPathComponent("macos-client-dev.sqlite")
                let devKeychain = OrbitKeychain(
                    service: "dev.orbit.desktop.beta.debug",
                    policy: OrbitKeychainPolicy(
                        useDataProtectionKeychain: false,
                        allowProtectedFileFallback: false
                    )
                )
                let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                    dbURL: devDbURL,
                    legacySeedURL: seedURL,
                    keychain: devKeychain
                )
                return (opened, true)
                #else
                if Bundle.main.bundleIdentifier == "dev.orbit.desktop.beta" {
                    let betaLoginKeychain = OrbitKeychain(
                        service: "dev.orbit.desktop.beta.security",
                        policy: OrbitKeychainPolicy(
                            useDataProtectionKeychain: false,
                            allowProtectedFileFallback: false
                        )
                    )
                    let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                        dbURL: productionDbURL,
                        legacySeedURL: seedURL,
                        keychain: betaLoginKeychain
                    )
                    return (opened, false)
                }
                #endif
            }
            throw OrbitDesktopBootstrapError.keychainFailure(detail)
        }
    }

    private func installMemoryPressureMonitorIfNeeded() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func startIdleMemoryMaintenanceLoopIfNeeded() {
        guard idleMaintenanceTask == nil else { return }
        let capturedGen = sessionGeneration
        idleMaintenanceTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 600_000_000_000) // 10 minutes
                } catch {
                    return
                }
                guard let self,
                      !Task.isCancelled,
                      self.session != nil,
                      self.sessionGeneration == capturedGen else {
                    return
                }
                if !self.activeAgentBusy {
                    self.performSoftMemoryTrim(keepRecentUnpinned: 6)
                }
            }
        }
    }

    /// Proactive, non-disruptive cache reclamation invoked after sustained background/idle periods
    /// so long-running macOS sessions stay lean without hurting conversation-switch latency.
    /// Keeps `OrbitStageMarkdownCache` intact (its bounded `NSCache` cost limits self-evict under
    /// real OS pressure; full purge remains in `handleMemoryPressure()`).
    public func performSoftMemoryTrim(keepRecentUnpinned: Int = 6) {
        hoverPrewarmTask?.cancel()
        hoverPrewarmTask = nil
        hoverPrewarmScope = nil
        var extraProtected = Set<OrbitSessionScopeKey>()
        if let activeScope {
            extraProtected.insert(activeScope)
        }
        stagePool.trimToRecent(maxUnpinned: keepRecentUnpinned, keeping: extraProtected)
        ui.trimFilePreviews(maxKeep: 3)
        workbench.trimToBudget(
            keepingHostId: activeComposerHostId,
            keepingCwd: activeCwd,
            keepingWorkspaceId: activeWorkspaceId
        )
        if let core = session?.core {
            Task.detached(priority: .utility) {
                await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.onMemoryPressure(level: 0)
                }
            }
        }
    }

    public func handleMemoryPressure() {
        hoverPrewarmTask?.cancel()
        hoverPrewarmTask = nil
        hoverPrewarmScope = nil
        bootPrewarmTask?.cancel()
        bootPrewarmTask = nil
        inFlightPrewarmScopes.removeAll()
        inFlightPrewarmLanes.removeAll()
        stagePool.trimForMemoryPressure()
        OrbitStageMarkdownCache.clearAll()
        OrbitMacStageLogic.clearCaches()
        OrbitMacStageOverviewLogic.clearSubagentCollectCache()
        OrbitOverviewLinkMetadataService.shared.purgeMemoryCaches()
        ui.trimFilePreviews(maxKeep: 1)
        onClearThumbnailCaches?()
        NotificationCenter.default.post(
            name: Self.didRequestClearComposerThumbnailCacheNotification,
            object: self
        )
        let activeDraft = composer.activeDraftKey
        composerParity.trimForMemoryPressure(keepingDraftKey: activeDraft)
        workbench.trimForMemoryPressure(
            keepingHostId: activeComposerHostId,
            keepingCwd: activeCwd,
            keepingWorkspaceId: activeWorkspaceId
        )
        if let core = session?.core {
            Task.detached(priority: .utility) {
                await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.onMemoryPressure(level: 2)
                }
            }
        }
        if attachmentsByDraftKey.count > 16 {
            attachmentsByDraftKey = attachmentsByDraftKey.filter { $0.key == activeDraft }
        }
        if ui.sessionCreatedPrsByScope.count > 16 {
            let keepWs = resolvedActiveWorkspaceCacheKey
            ui.sessionCreatedPrsByScope = ui.sessionCreatedPrsByScope.filter { $0.key == keepWs }
        }
        var pinnedPatrolKeys: Set<String> = [resolvedActiveWorkspaceCacheKey]
        for (wsKey, running) in workbench.isPatrolRunningByWorkspaceKey where running {
            pinnedPatrolKeys.insert(wsKey)
        }
        ui.trimPatrolReports(keepingKeys: pinnedPatrolKeys)
        if remoteDraftScopeSeqByKey.count > 64 {
            remoteDraftScopeSeqByKey.removeAll()
        }
        if lastCheckedApprovalSeqByScope.count > 64 {
            lastCheckedApprovalSeqByScope.removeAll()
        }
        if composerDraftSyncGenerationByWireKey.count > 64 {
            let liveKeys = Set(composerDraftSyncTaskByWireKey.keys)
            composerDraftSyncGenerationByWireKey = composerDraftSyncGenerationByWireKey.filter { liveKeys.contains($0.key) }
            composerDraftSyncPendingImmediateByWireKey = composerDraftSyncPendingImmediateByWireKey.filter { liveKeys.contains($0.key) }
        }
        var liveAgentScopes = Set<String>()
        var liveGoalKeys = Set<String>()
        for (hid, detail) in fleet.hostDetailsById {
            for ag in detail.agents where ag.archivedAtRfc3339 == nil {
                liveAgentScopes.insert("\(hid)::\(ag.agentId)")
            }
            for goal in detail.goalRuns {
                liveGoalKeys.insert("\(hid)::\(goal.goalId)")
            }
        }
        notifications.pruneToLiveScopes(liveAgentScopes: liveAgentScopes, liveGoalKeys: liveGoalKeys)
    }

    public func shutdown() {
        sessionGeneration &+= 1
        hasCompletedInitialBootstrap = false
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        backgroundSoftTrimTask?.cancel()
        backgroundSoftTrimTask = nil
        idleMaintenanceTask?.cancel()
        idleMaintenanceTask = nil
        invalidationDrainToken &+= 1
        invalidationDrainTask?.cancel()
        invalidationDrainTask = nil
        pendingInvalidationBatch = OrbitCoreInvalidationBatch()
        timelineDrainToken &+= 1
        timelineDrainTask?.cancel()
        timelineDrainTask = nil
        appLifecycleSequence &+= 1
        appLifecycleTask?.cancel()
        appLifecycleTask = nil
        isAppCoreInBackground = false
        pendingTimelineInvalidations.removeAll()
        lastObservedActiveStagePermissionCount = 0
        lastObservedActiveInsightsSubagents.removeAll()
        settingsRefreshGenerationByResource.removeAll()
        inspectorRefreshGenerationByTabKey.removeAll()
        selectSessionTask?.cancel()
        selectSessionTask = nil
        hoverPrewarmTask?.cancel()
        hoverPrewarmTask = nil
        hoverPrewarmScope = nil
        bootPrewarmTask?.cancel()
        bootPrewarmTask = nil
        inFlightPrewarmScopes.removeAll()
        inFlightPrewarmLanes.removeAll()
        sidebarSearchTask?.cancel()
        sidebarSearchTask = nil
        approvalNotificationGeneration &+= 1
        approvalNotificationTask?.cancel()
        approvalNotificationTask = nil
        pendingApprovalNotificationRescan = false
        uiPreferencesWriteTailTask?.cancel()
        uiPreferencesWriteTailTask = nil
        inFlightUiPreferenceWrites = 0
        pendingSidebarRefreshAfterUiPrefsWrite = false
        pendingUiPreferencesHydrationAfterWrite = false
        lastHydratedUiDefaultSessionMode = nil
        lastHydratedUiDefaultProvider = nil
        lastHydratedUiModelByProvider.removeAll()
        lastHydratedUiEffortByProvider.removeAll()
        lastHydratedUiFastModeByProvider.removeAll()
        for (_, task) in composerDraftSyncTaskByWireKey {
            task.cancel()
        }
        composerDraftSyncTaskByWireKey.removeAll()
        composerDraftSyncGenerationByWireKey.removeAll()
        composerDraftSyncPendingImmediateByWireKey.removeAll()
        toastClearTask?.cancel()
        toastClearTask = nil
        eventBridge?.stop()
        eventBridge = nil
        OrbitTerminalSurfaceRegistry.shared.closeAll()
        OrbitMacBrowserSurfaceRegistry.shared.closeAll()
        workbench.resetAll()
        composerParity.resetAll()
        notifications.resetTrackingState()
        ui.resetTransientState()
        onClearThumbnailCaches?()
        NotificationCenter.default.post(
            name: Self.didRequestClearComposerThumbnailCacheNotification,
            object: self
        )
        sidePanel.persist()
        stagePool.resetAll()
        fleet.reset()
        composer.resetAll()
        OrbitMacDisclosureCoordinator.shared.clear()
        OrbitStageMarkdownCache.clearAll()
        activeStageStore = nil
        _fallbackActiveTerminalId = nil
        activeGitReview = nil
        activeWorkspaceBoard = nil
        activeWorkspaceScripts.removeAll()
        activeArtifacts.removeAll()
        activeArtifactDetail = nil
        installedPluginsByHost.removeAll()
        sandboxPolicyByHost.removeAll()
        taskRoutingPolicyJsonByHost.removeAll()
        voiceConfigJsonByHost.removeAll()
        cliHarnessesJsonByHost.removeAll()
        _fallbackInstalledPlugins.removeAll()
        _fallbackSandboxPolicy = nil
        _fallbackTaskRoutingPolicyJson = ""
        _fallbackVoiceConfigJson = ""
        _fallbackCliHarnessesJson = ""
        attachmentsByDraftKey.removeAll()
        remoteDraftSnapshotSeqByHost.removeAll()
        remoteDraftScopeSeqByKey.removeAll()
        remoteSyncedComposerScopesByHost.removeAll()
        locallyEditedComposerWireScopes.removeAll()
        locallyEditedComposerWireScopeOrder.removeAll()
        onlineDraftSyncHostIds.removeAll()
        reconciledOptimisticPairsByHost.removeAll()
        replacedOptimisticAgentMapByHost.removeAll()
        lastCheckedApprovalSeqByScope.removeAll()
        notifiedApprovalRequestIds.removeAll()
        notifiedApprovalOrder.removeAll()
        workspaceFilesLoadedKey = nil
        workspaceFilesLoadingKey = nil
        for (_, task) in inFlightFilePreviewTasksByKey {
            task.cancel()
        }
        inFlightFilePreviewTasksByKey.removeAll()
        activeFilePreview = nil
        activeFilePreviewPath = nil
        if !activeWorkspaceFiles.isEmpty {
            activeWorkspaceFiles = []
            workspaceFilesVersion &+= 1
        }
        if !slashCommands.isEmpty {
            slashCommands = []
            slashCommandsVersion &+= 1
        }
        session = nil
        syncDerivedActiveState()
    }

    /// Evicts app-store scoped/draft/wire/registry/pool caches for hosts absent from `liveHostIds`.
    /// Returns `true` when the active host selection was removed or no live hosts remain.
    func pruneAppStoreScopedHostCaches(keeping liveHostIds: Set<String>) -> Bool {
        func belongsToLiveHostScoped(_ key: String) -> Bool {
            guard !liveHostIds.isEmpty, let sep = key.range(of: "::") else { return false }
            return liveHostIds.contains(String(key[..<sep.lowerBound]))
        }
        func belongsToLiveHostDraftKey(_ key: String) -> Bool {
            guard !liveHostIds.isEmpty else { return false }
            if key.hasPrefix("draft::") {
                return liveHostIds.contains(String(key.dropFirst("draft::".count)))
            }
            return belongsToLiveHostScoped(key)
        }
        func collectPrefixHost(_ key: String, into set: inout Set<String>) {
            guard let sep = key.range(of: "::") else { return }
            let host = String(key[..<sep.lowerBound])
            if !host.isEmpty && !liveHostIds.contains(host) {
                set.insert(host)
            }
        }

        var removedHostIds = Set<String>()
        for host in ui.terminalTabsByHost.keys where !liveHostIds.contains(host) { removedHostIds.insert(host) }
        for host in installedPluginsByHost.keys where !liveHostIds.contains(host) { removedHostIds.insert(host) }
        for host in workbench.artifactsByHost.keys where !liveHostIds.contains(host) { removedHostIds.insert(host) }
        for host in remoteDraftSnapshotSeqByHost.keys where !liveHostIds.contains(host) { removedHostIds.insert(host) }
        for host in sidebarPrefs.paLastVisitMsByHost.keys where !liveHostIds.contains(host) { removedHostIds.insert(host) }
        for scope in stagePool.storesByScope.keys where !liveHostIds.contains(scope.hostId) { removedHostIds.insert(scope.hostId) }
        for scope in sidePanel.model.scopes.keys where !liveHostIds.contains(scope.hostId) { removedHostIds.insert(scope.hostId) }
        for key in workbench.workspaceFilesByKey.keys { collectPrefixHost(key, into: &removedHostIds) }
        for key in workbench.isLaunchpadActiveByScopeKey.keys { collectPrefixHost(key, into: &removedHostIds) }

        if liveHostIds.isEmpty {
            OrbitTerminalSurfaceRegistry.shared.closeAll()
            OrbitMacBrowserSurfaceRegistry.shared.closeAll()
        } else {
            for (hostId, tabs) in ui.terminalTabsByHost where !liveHostIds.contains(hostId) {
                for tab in tabs {
                    OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: tab.terminalId)
                }
            }
            for removedHost in removedHostIds {
                OrbitMacBrowserSurfaceRegistry.shared.evictScope(prefix: "\(removedHost)::")
            }
        }

        if attachmentsByDraftKey.keys.contains(where: { !belongsToLiveHostDraftKey($0) }) {
            attachmentsByDraftKey = attachmentsByDraftKey.filter { belongsToLiveHostDraftKey($0.key) }
        }
        if remoteDraftScopeSeqByKey.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            remoteDraftScopeSeqByKey = remoteDraftScopeSeqByKey.filter { belongsToLiveHostScoped($0.key) }
        }
        if lastCheckedApprovalSeqByScope.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            lastCheckedApprovalSeqByScope = lastCheckedApprovalSeqByScope.filter { belongsToLiveHostScoped($0.key) }
        }
        if sessionTelemetryByScopeKey.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            sessionTelemetryByScopeKey = sessionTelemetryByScopeKey.filter { belongsToLiveHostScoped($0.key) }
            sessionTelemetryOrder.removeAll { !belongsToLiveHostScoped($0) }
        }
        for (scopeKey, task) in Array(sessionTelemetryRefreshTaskByScopeKey) where !belongsToLiveHostScoped(scopeKey) {
            task.cancel()
            sessionTelemetryRefreshTaskByScopeKey.removeValue(forKey: scopeKey)
        }
        for (wireKey, task) in Array(composerDraftSyncTaskByWireKey) where !belongsToLiveHostScoped(wireKey) {
            task.cancel()
            composerDraftSyncTaskByWireKey.removeValue(forKey: wireKey)
        }
        if composerDraftSyncGenerationByWireKey.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            composerDraftSyncGenerationByWireKey = composerDraftSyncGenerationByWireKey.filter {
                belongsToLiveHostScoped($0.key)
            }
        }
        if composerDraftSyncPendingImmediateByWireKey.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            composerDraftSyncPendingImmediateByWireKey = composerDraftSyncPendingImmediateByWireKey.filter {
                belongsToLiveHostScoped($0.key)
            }
        }
        if locallyEditedComposerWireScopes.contains(where: { !belongsToLiveHostScoped($0) }) {
            locallyEditedComposerWireScopes = locallyEditedComposerWireScopes.filter { belongsToLiveHostScoped($0) }
            locallyEditedComposerWireScopeOrder.removeAll { !belongsToLiveHostScoped($0) }
        }
        for (key, task) in Array(inFlightFilePreviewTasksByKey) where !belongsToLiveHostScoped(key) {
            task.cancel()
            inFlightFilePreviewTasksByKey.removeValue(forKey: key)
        }
        if inspectorRefreshGenerationByTabKey.keys.contains(where: { key in
            guard key.contains("::") else { return false }
            return !belongsToLiveHostScoped(key)
        }) {
            inspectorRefreshGenerationByTabKey = inspectorRefreshGenerationByTabKey.filter { key, _ in
                !key.contains("::") || belongsToLiveHostScoped(key)
            }
        }
        if settingsRefreshGenerationByResource.keys.contains(where: { key in
            guard let sep = key.range(of: "::") else { return false }
            return !liveHostIds.contains(String(key[sep.upperBound...]))
        }) {
            settingsRefreshGenerationByResource = settingsRefreshGenerationByResource.filter { key, _ in
                guard let sep = key.range(of: "::") else { return true }
                return liveHostIds.contains(String(key[sep.upperBound...]))
            }
        }
        if sidebarPrefs.paLastVisitMsByHost.keys.contains(where: { !liveHostIds.contains($0) }) {
            sidebarPrefs.paLastVisitMsByHost = sidebarPrefs.paLastVisitMsByHost.filter {
                liveHostIds.contains($0.key)
            }
        }

        for scope in Array(stagePool.storesByScope.keys) where !liveHostIds.contains(scope.hostId) {
            stagePool.evict(scope)
        }
        if let active = activeStageStore, !liveHostIds.contains(active.scope.hostId) {
            activeStageStore = nil
        }

        for scope in Array(sidePanel.model.scopes.keys) where !liveHostIds.contains(scope.hostId) {
            sidePanel.dropScope(scope)
        }
        if let insp = activeInspectorScope, !liveHostIds.contains(insp.hostId) {
            sidePanel.setActiveScope(hostId: nil, agentId: nil)
        }

        if let selHost = fleet.selectedHostId, !liveHostIds.contains(selHost) {
            let nextHost = fleet.hosts.first(where: { liveHostIds.contains($0.hostId) })?.hostId
            fleet.selectSession(hostId: nextHost, agentId: nil)
            if activeFilePreview != nil || activeFilePreviewPath != nil {
                clearFilePreview()
            }
            return true
        }
        if liveHostIds.isEmpty {
            if activeFilePreview != nil || activeFilePreviewPath != nil {
                clearFilePreview()
            }
            return true
        }
        return false
    }

    public static func resolveOrbitHomeDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["ORBIT_HOME"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orbit", isDirectory: true)
    }

    // MARK: - Initial Session Selection

    private static func isConversationActiveUnderUnreadFilter(_ conv: FfiSidebarConversation) -> Bool {
        let a = conv.agent
        return a.isRunning
            || a.hasBackgroundTasks
            || a.hasArmedTimers
            || a.hasRunningSubagents
            || a.hasPendingAsyncWork
            || a.isAwaitingPermission
    }

    public func autoSelectInitialSessionIfNeeded() {
        guard workspacePanel == .conversation, activeScope == nil, !isDraftNewSession else { return }
        let sidebar = fleet.sidebar
        let isActiveUnreadOnly = fleet.filter == .activeUnread

        func isSelectable(_ item: FfiSidebarConversation) -> Bool {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(item.agent) else { return false }
            if isActiveUnreadOnly {
                return Self.isConversationActiveUnderUnreadFilter(item)
            }
            return true
        }

        func findSelectableConversation(hostId: String, agentId: String) -> FfiSidebarConversation? {
            guard let sidebar else { return nil }
            if let hit = sidebar.needsAttention.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               isSelectable(hit) {
                return hit
            }
            if let hit = sidebar.pinnedConversations.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               isSelectable(hit) {
                return hit
            }
            for project in sidebar.projects where project.hostId == hostId {
                if let hit = project.unclassifiedConversations.first(where: { $0.agent.agentId == agentId }),
                   isSelectable(hit) {
                    return hit
                }
                for ws in project.workspaces {
                    if let hit = ws.conversations.first(where: { $0.agent.agentId == agentId }),
                       isSelectable(hit) {
                        return hit
                    }
                }
                if let hit = project.conversations.first(where: { $0.agent.agentId == agentId }),
                   isSelectable(hit) {
                    return hit
                }
            }
            return nil
        }

        if let saved = windowPreferences?.lastSelectedSession,
           let restored = findSelectableConversation(hostId: saved.hostId, agentId: saved.agentId) {
            selectSession(hostId: restored.hostId, agentId: restored.agent.agentId)
            return
        }

        if let firstAttention = sidebar?.needsAttention.first(where: isSelectable) {
            selectSession(hostId: firstAttention.hostId, agentId: firstAttention.agent.agentId)
            return
        }
        if let firstPinned = sidebar?.pinnedConversations.first(where: isSelectable) {
            selectSession(hostId: firstPinned.hostId, agentId: firstPinned.agent.agentId)
            return
        }

        let projects = sidebar?.projects ?? []
        for project in projects where !isProjectCollapsed(project) {
            if let conv = project.unclassifiedConversations.first(where: isSelectable) {
                selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                return
            }
            for ws in project.workspaces where isWorkspaceExpandedInSidebar(ws) {
                if let conv = ws.conversations.first(where: isSelectable) {
                    selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                    return
                }
            }
            if project.unclassifiedConversations.isEmpty && project.workspaces.isEmpty,
               let conv = project.conversations.first(where: isSelectable) {
                selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                return
            }
        }

        for project in projects {
            if let conv = project.unclassifiedConversations.first(where: isSelectable)
                ?? project.conversations.first(where: isSelectable)
                ?? project.workspaces.lazy.compactMap({ $0.conversations.first(where: isSelectable) }).first {
                selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                return
            }
        }

        if let firstHost = fleet.hosts.first {
            startNewSessionDraft(hostId: firstHost.hostId, cwd: "~")
        }
    }

    // MARK: - Toasts & Deep Links

    public func showToast(
        _ message: String,
        style: OrbitMacToast.Style = .info,
        actionLabel: String? = nil,
        actionKind: OrbitMacToast.ActionKind? = nil,
        durationSeconds: TimeInterval = 3.5
    ) {
        let toast = OrbitMacToast(
            message: message,
            style: style,
            actionLabel: actionLabel,
            actionKind: actionKind
        )
        toastBanner = message
        ui.activeToast = toast
        toastRemainingDuration = max(1.5, durationSeconds)
        toastScheduledAt = nil
        toastClearTask?.cancel()
        toastClearTask = nil
        if !isToastHoverPaused {
            scheduleToastAutoDismiss(toastId: toast.id, message: message, delaySeconds: toastRemainingDuration)
        }
    }

    public func setToastHoverPaused(_ paused: Bool) {
        guard isToastHoverPaused != paused else { return }
        isToastHoverPaused = paused
        guard let active = ui.activeToast else {
            toastClearTask?.cancel()
            toastClearTask = nil
            toastScheduledAt = nil
            return
        }
        if paused {
            if let started = toastScheduledAt {
                let elapsed = Date().timeIntervalSince(started)
                toastRemainingDuration = max(1.2, toastRemainingDuration - elapsed)
            }
            toastClearTask?.cancel()
            toastClearTask = nil
            toastScheduledAt = nil
        } else {
            scheduleToastAutoDismiss(
                toastId: active.id,
                message: active.message,
                delaySeconds: max(1.2, toastRemainingDuration)
            )
        }
    }

    private func scheduleToastAutoDismiss(toastId: String, message: String, delaySeconds: TimeInterval) {
        toastClearTask?.cancel()
        toastScheduledAt = Date()
        let nanos = UInt64(max(0.5, delaySeconds) * 1_000_000_000)
        toastClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            guard let self, !self.isToastHoverPaused else { return }
            if self.ui.activeToast?.id == toastId {
                self.ui.activeToast = nil
            }
            if self.toastBanner == message {
                self.toastBanner = nil
            }
            self.toastScheduledAt = nil
        }
    }

    public func dismissToast() {
        toastClearTask?.cancel()
        toastClearTask = nil
        toastScheduledAt = nil
        isToastHoverPaused = false
        ui.activeToast = nil
        toastBanner = nil
    }

    public func handleDeepLink(_ url: URL) {
        guard bootState == .ready else {
            pendingDeepLinkURL = url
            return
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        if components.host == "session" {
            let queryItems = components.queryItems ?? []
            if let hostId = queryItems.first(where: { $0.name == "host_id" })?.value,
               let agentId = queryItems.first(where: { $0.name == "agent_id" })?.value,
               !hostId.isEmpty, !agentId.isEmpty {
                let seqParam = queryItems.first(where: { $0.name == "seq" })?.value.flatMap(UInt64.init)
                selectSession(hostId: hostId, agentId: agentId, jumpToSeq: seqParam)
            }
        } else if components.host == "pair" || url.absoluteString.lowercased().hasPrefix("orbit://pair") {
            let rawUri = url.absoluteString
            ui.pairingUriPrefill = rawUri
            requestedSettingsSection = .hosts
            onOpenSettingsRequested?(.hosts)
            showToast(OrbitL10n.tr("Pairing link ready in Hosts settings"), style: .info)
        }
    }
}
