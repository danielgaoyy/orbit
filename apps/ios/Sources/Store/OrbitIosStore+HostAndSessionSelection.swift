import Foundation

// MARK: - Fleet, Host Selection, Draft Persistence & Optimistic Agent ID Reconciliation

extension OrbitIosStore {

    public func reloadFleet() {
        guard let core, !isDemoChatMode else { return }
        sidebarUpstreamReads += 1
        fleetFetchEpoch &+= 1
        let epoch = fleetFetchEpoch
        let reorderGeneration = projectReorderGeneration
        coreReadQueue.async { [weak self] in
            let snap = core.fleetOverview()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishSidebarUpstreamRead() }
                guard self.fleetFetchEpoch == epoch, !self.isDemoChatMode, self.core === core else { return }
                let wasInitialLoad = !self.hasCompletedInitialFleetLoad
                if wasInitialLoad {
                    self.hasCompletedInitialFleetLoad = true
                }
                var fleetDidChange = wasInitialLoad
                let removedHosts = Set(self.hosts.map(\.hostId))
                    .union(self.hostDetailsByHostId.keys).subtracting(snap.hosts.map(\.hostId))
                if !removedHosts.isEmpty { fleetDidChange = true }
                if self.hosts != snap.hosts {
                    self.hosts = snap.hosts
                    fleetDidChange = true
                }
                for host in snap.hosts {
                    self.trackHostDraftSyncConnectivity(hostId: host.hostId, card: host)
                }
                for hostId in removedHosts { self.purgeHostCaches(hostId) }
                if self.projects != snap.projects {
                    self.projects = snap.projects
                    fleetDidChange = true
                }
                if self.projectReorderRollback == nil, self.projectReorderGeneration == reorderGeneration,
                   self.projectOrder != snap.projectOrder {
                    self.projectOrder = snap.projectOrder
                    fleetDidChange = true
                }
                if self.totalPendingApprovals != snap.totalPendingApprovals {
                    self.totalPendingApprovals = snap.totalPendingApprovals
                    fleetDidChange = true
                }

                var hydratedHostIds = Set<String>()
                if self.selectedHostId == nil, let firstHost = snap.hosts.first {
                    self.selectHost(firstHost.hostId)
                    hydratedHostIds.insert(firstHost.hostId)
                    fleetDidChange = true
                } else if let hid = self.selectedHostId, !snap.hosts.contains(where: { $0.hostId == hid }) {
                    fleetDidChange = true
                    if let nextId = snap.hosts.first?.hostId {
                        self.selectHost(nextId)
                        hydratedHostIds.insert(nextId)
                    } else {
                        self.selectedHostId = nil
                        self.currentHostDetail = nil
                        self.selectedAgentId = nil
                        self.agentStage = nil
                        self.agentStageHostId = nil
                        self.agentStageScopeKey = nil
                        self.activeCwd = "~"
                        self.draftWorkspaceId = nil
                    }
                } else if !self.didConsumeInitialSelection, let hid = self.selectedHostId {
                    self.didConsumeInitialSelection = true
                    self.selectHost(hid)
                    hydratedHostIds.insert(hid)
                    fleetDidChange = true
                }
                for host in snap.hosts where self.hostDetailsByHostId[host.hostId] == nil && !hydratedHostIds.contains(host.hostId) {
                    self.reloadHostDetail(host.hostId)
                }
                if fleetDidChange {
                    self.refreshSidebar()
                    self.refreshGlobalPendingDecisions()
                    self.syncLiveActivityFromFleetState()
                    self.scheduleRefreshResolvedModelSelection()
                }
            }
        }
    }

    func currentComposerScopeKey() -> String {
        OrbitComposerLogic.scopedDraftKey(
            hostId: selectedHostId,
            agentId: selectedAgentId,
            draftWorkspaceId: draftWorkspaceId,
            draftCwd: activeCwd
        )
    }

    func scheduleSaveAndPersistComposerDraft() {
        saveCurrentComposerDraft()
        pendingDraftPersistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.flushPersistedComposerDraftsNow()
            }
        }
        pendingDraftPersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300), execute: work)
    }

    func saveCurrentComposerDraft() {
        let key = activeComposerScopeKey.isEmpty ? currentComposerScopeKey() : activeComposerScopeKey
        let hasContent = !composerText.isEmpty
            || slashDirective != nil
            || !attachedContexts.isEmpty
            || !quotedDiffSnippets.isEmpty
            || !registeredInlineMentions.isEmpty
        if hasContent {
            composerDraftsByScope[key] = OrbitScopeComposerDraft(
                text: composerText,
                slashDirective: slashDirective,
                attachedContexts: attachedContexts,
                quotedDiffSnippets: quotedDiffSnippets,
                registeredInlineMentions: registeredInlineMentions,
                isFromRemote: composerState.isActiveDraftFromRemote && !composerText.isEmpty
            )
        } else {
            composerDraftsByScope.removeValue(forKey: key)
        }
    }

    func restoreComposerDraftForCurrentScope() {
        let nextKey = currentComposerScopeKey()
        if activeComposerScopeKey != nextKey && composerState.isAutocompleteActive {
            composerState.isAutocompleteActive = false
        }
        activeComposerScopeKey = nextKey
        isRestoringDraft = true
        if let saved = composerDraftsByScope[nextKey] {
            composerState.isActiveDraftFromRemote = saved.isFromRemote && !saved.text.isEmpty
            composerText = saved.text
            slashDirective = saved.slashDirective
            attachedContexts = saved.attachedContexts
            quotedDiffSnippets = saved.quotedDiffSnippets
            registeredInlineMentions = saved.registeredInlineMentions
        } else {
            composerState.isActiveDraftFromRemote = false
            composerText = ""
            slashDirective = nil
            attachedContexts = []
            quotedDiffSnippets = []
            registeredInlineMentions = []
        }
        isRestoringDraft = false
        composerState.activateSqliteDraftScope(
            hostId: selectedHostId,
            agentId: selectedAgentId,
            draftWorkspaceId: draftWorkspaceId,
            draftCwd: activeCwd,
            store: self
        )
    }

    func flushPersistedComposerDraftsNow() {
        guard let draftURL = composerDraftFileURL else { return }
        pendingDraftPersistWorkItem?.cancel()
        pendingDraftPersistWorkItem = nil
        var encodedMap: [String: PersistedComposerDraftDTO] = [:]
        for (scopeKey, draft) in composerDraftsByScope {
            let ctxs: [PersistedComposerContextDTO] = draft.attachedContexts.compactMap { item in
                switch item {
                case let .file(path):
                    return PersistedComposerContextDTO(kind: "file", id: nil, label: path, secondary: nil, content: nil, staged: nil, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .gitDiff(staged, label):
                    return PersistedComposerContextDTO(kind: "gitDiff", id: nil, label: label, secondary: nil, content: nil, staged: staged, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .terminalOutput(label, content):
                    return PersistedComposerContextDTO(kind: "terminalOutput", id: nil, label: label, secondary: nil, content: content, staged: nil, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .assistantQuote(id, label, excerpt):
                    return PersistedComposerContextDTO(kind: "assistantQuote", id: id, label: label, secondary: nil, content: excerpt, staged: nil, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .stagedImage(id, filename, remotePath, _, sizeBytes, isUploading) where !isUploading && remotePath != nil:
                    return PersistedComposerContextDTO(kind: "stagedImage", id: id, label: filename, secondary: remotePath, content: nil, staged: nil, lineNumber: nil, sizeBytes: sizeBytes, lineCount: nil)
                case let .stagedFile(id, filename, remotePath, sizeBytes, isUploading) where !isUploading && remotePath != nil:
                    return PersistedComposerContextDTO(kind: "stagedFile", id: id, label: filename, secondary: remotePath, content: nil, staged: nil, lineNumber: nil, sizeBytes: sizeBytes, lineCount: nil)
                case let .inlineFile(id, filename, content, lineCount, sizeBytes):
                    return PersistedComposerContextDTO(kind: "inlineFile", id: id, label: filename, secondary: nil, content: content, staged: nil, lineNumber: nil, sizeBytes: sizeBytes, lineCount: lineCount)
                default:
                    return nil
                }
            }
            let quotes: [PersistedQuotedDiffDTO] = draft.quotedDiffSnippets.map { q in
                let kindTag: String = switch q.kind {
                case .added: "added"
                case .removed: "removed"
                case .context: "context"
                case .hunkHeader: "hunkHeader"
                case .meta: "meta"
                }
                return PersistedQuotedDiffDTO(id: q.id, path: q.path, lineNumber: q.lineNumber, kindTag: kindTag, content: q.content)
            }
            encodedMap[scopeKey] = PersistedComposerDraftDTO(
                text: draft.text,
                slashDirectiveRaw: draft.slashDirective?.rawValue,
                contexts: ctxs,
                quotes: quotes,
                isFromRemote: draft.isFromRemote ? true : nil
            )
        }
        draftPersistQueue.async {
            guard let data = try? JSONEncoder().encode(encodedMap) else { return }
            try? data.write(to: draftURL, options: [.atomic])
        }
    }

    nonisolated static func parsePersistedComposerDrafts(from url: URL) -> [String: OrbitScopeComposerDraft] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: PersistedComposerDraftDTO].self, from: data) else {
            return [:]
        }
        var restored: [String: OrbitScopeComposerDraft] = [:]
        for (scopeKey, dto) in decoded {
            let contexts: [ComposerContextItem] = dto.contexts.compactMap { c in
                switch c.kind {
                case "file":
                    guard let path = c.label else { return nil }
                    return .file(path: path)
                case "gitDiff":
                    guard let label = c.label else { return nil }
                    return .gitDiff(staged: c.staged ?? false, label: label)
                case "terminalOutput":
                    return .terminalOutput(label: c.label ?? "@terminal", content: c.content ?? "")
                case "assistantQuote":
                    return .assistantQuote(id: c.id ?? UUID().uuidString, label: c.label ?? "Quote", excerpt: c.content ?? "")
                case "stagedImage":
                    return .stagedImage(id: c.id ?? UUID().uuidString, filename: c.label ?? "image.png", remotePath: c.secondary, previewData: Data(), sizeBytes: c.sizeBytes ?? 0, isUploading: false)
                case "stagedFile":
                    return .stagedFile(id: c.id ?? UUID().uuidString, filename: c.label ?? "file", remotePath: c.secondary, sizeBytes: c.sizeBytes ?? 0, isUploading: false)
                case "inlineFile":
                    return .inlineFile(id: c.id ?? UUID().uuidString, filename: c.label ?? "file", content: c.content ?? "", lineCount: c.lineCount ?? 0, sizeBytes: c.sizeBytes ?? 0)
                default:
                    return nil
                }
            }
            let quotes: [QuotedDiffSnippet] = dto.quotes.map { q in
                let kind: FfiDiffLineKind = switch q.kindTag {
                case "added", "add": .added
                case "removed", "remove": .removed
                case "hunkHeader": .hunkHeader
                case "meta": .meta
                default: .context
                }
                return QuotedDiffSnippet(id: q.id, path: q.path, lineNumber: q.lineNumber, kind: kind, content: q.content)
            }
            restored[scopeKey] = OrbitScopeComposerDraft(
                text: dto.text,
                slashDirective: dto.slashDirectiveRaw.flatMap { OrbitSlashDirective(rawValue: $0) },
                attachedContexts: contexts,
                quotedDiffSnippets: quotes,
                registeredInlineMentions: [],
                isFromRemote: dto.isFromRemote ?? false
            )
        }
        return restored
    }

    func loadPersistedComposerDrafts(from url: URL) {
        self.composerDraftsByScope = Self.parsePersistedComposerDrafts(from: url)
    }

    func draftModelKey(hostId: String? = nil, for provider: FfiProviderKind) -> String {
        "\(hostId ?? selectedHostId ?? "")::\(provider)"
    }

    public func selectHost(_ hostId: String) {
        #if DEBUG
        OrbitPerfProbe.shared.record(event: "select_host", detail: ["host_id": hostId])
        #endif
        didConsumeInitialSelection = true
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        isDrawerOpen = false
        let changed = selectedHostId != hostId
        if changed {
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
            workspaceFilesList = []
            isPadDiffInspectorVisible = false
            inlineSubagentInspectorTarget = nil
            sidePanelScopeStore.setActiveScope(hostId: nil, agentId: nil)
            resetActiveSessionOccupancyState(clearInsights: true)
            activeCwd = "~"
            activeExtraDirs = []
            draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
            draftWorkspaceId = nil
            draftWorktreeRepoPath = nil
            gitReview = nil
            terminalScreen = nil
            resetSelectedHostTransientProjections()
            if let hostDefault = hostDefaultComposerSelections[hostId] {
                selectedProvider = hostDefault.provider
                selectedModel = hostDefault.modelId
                selectedEffort = hostDefault.effort
                hasSyncedLiveCatalogDefault = hostDefault.modelId != nil
            } else if let saved = draftSelectionsByHostProvider[draftModelKey(hostId: hostId, for: selectedProvider)] {
                selectedModel = saved.modelId
                selectedEffort = saved.effort
                hasSyncedLiveCatalogDefault = true
            } else {
                hasSyncedLiveCatalogDefault = false
                selectedModel = nil
                selectedEffort = nil
            }
        }
        selectedHostId = hostId
        UserDefaults.standard.set(hostId, forKey: Self.lastSelectedHostIdDefaultsKey)
        if changed {
            currentHostDetail = hostDetailsByHostId[hostId]
            let resolvedInitialCwd = defaultDraftCwd(forHostId: hostId)
            if !resolvedInitialCwd.isEmpty && resolvedInitialCwd != "~" {
                updateActiveWorkspaceCwd(resolvedInitialCwd)
            }
            restoreComposerDraftForCurrentScope()
            hydrateRemoteSyncedComposerDraft(hostId: hostId, agentId: nil)
        }
        let shouldConnect = OrbitFormatters.shouldConnectHostOnRefresh(connectionState(forHostId: hostId))
        if let core {
            coreWriteQueue.async {
                if shouldConnect {
                    core.connectHost(hostId: hostId)
                }
                core.refreshHost(hostId: hostId)
                core.refreshProviderModels(hostId: hostId, forceRefresh: false)
                core.refreshQuotas(hostId: hostId)
            }
        }
        reloadHostDetail(hostId)
        refreshUsageInsights()
        refreshSidebar()
        refreshGlobalPendingDecisions()
        refreshPersonalAgentBriefingState()
        maybeOpenPendingLaunchPadDiff()
        scheduleRefreshResolvedModelSelection()
    }

    func connectionState(forHostId hostId: String) -> FfiConnectionState? {
        if let host = hosts.first(where: { $0.hostId == hostId }) {
            return host.connectionState
        }
        return hostDetailsByHostId[hostId]?.host.connectionState
    }

    public func reloadHostDetail(_ hostId: String) {
        if isDemoChatMode && hostId == "demo-host" {
            return
        }
        guard let core else { return }
        sidebarUpstreamReads += 1
        let nextEpoch = (hostDetailFetchEpochs[hostId] ?? 0) &+ 1
        hostDetailFetchEpochs[hostId] = nextEpoch
        let previousDetail = hostDetailsByHostId[hostId]
        let prevCurrent = selectedHostId == hostId ? selectedHostDetail : nil
        let selectionEpoch = hostSelectionEpoch
        coreReadQueue.async { [weak self] in
            let detail = core.hostDetail(hostId: hostId)
            let didChange: Bool
            if let previousDetail, let detail {
                didChange = !OrbitFleetStore.hostDetailEqualsIgnoringRevision(previousDetail, detail)
            } else {
                didChange = previousDetail != detail
            }
            let currentDidChange: Bool
            if let prevCurrent, let detail {
                currentDidChange = !OrbitFleetStore.hostDetailEqualsIgnoringRevision(prevCurrent, detail)
            } else {
                currentDidChange = prevCurrent != detail
            }
            let activeScheduleCount = detail?.schedules.reduce(0) { count, schedule in
                count + (schedule.status == .active ? 1 : 0)
            } ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishSidebarUpstreamRead() }
                guard let detail, self.core === core, self.hostDetailFetchEpochs[hostId] == nextEpoch else { return }
                // A host switch seeds currentHostDetail from the host cache.
                let didChangeForSelection = self.hostSelectionEpoch == selectionEpoch ? currentDidChange : didChange
                self.applyReloadedHostDetail(
                    hostId: hostId,
                    detail: detail,
                    didChange: didChange,
                    currentDidChange: didChangeForSelection,
                    activeScheduleCount: activeScheduleCount
                )
            }
        }
    }

    /// Centralizes optimistic-to-permanent agent ID migration (`opt_* -> ag_*`):
    /// updates `selectedAgentId`, activates SQLite draft & side-panel scopes, migrates
    /// per-session maps (queues, plan shelf, seen/prompt cursors, stage scope), resets
    /// in-flight stage fetches, and triggers a clean stage + occupancy refresh.
    func reconcileSelectedAgentId(hostId: String, from oldAgentId: String, to newAgentId: String) {
        guard selectedHostId == hostId,
              selectedAgentId == oldAgentId,
              !newAgentId.isEmpty,
              oldAgentId != newAgentId else { return }

        let prevScope = activeComposerScopeKey
        let oldKey = "\(hostId)::\(oldAgentId)"
        let newKey = "\(hostId)::\(newAgentId)"

        if let queued = queuedPromptsByAgent.removeValue(forKey: oldKey), !queued.isEmpty {
            var existing = queuedPromptsByAgent[newKey] ?? []
            existing.append(contentsOf: queued)
            queuedPromptsByAgent[newKey] = existing
        }
        if let wasRun = lastKnownRunningByAgentKey.removeValue(forKey: oldKey) {
            lastKnownRunningByAgentKey[newKey] = wasRun
        }
        if let dismissedPlan = dismissedPlanVersionBySession.removeValue(forKey: oldKey),
           dismissedPlanVersionBySession[newKey] == nil {
            dismissedPlanVersionBySession[newKey] = dismissedPlan
        }
        if observedLivePlanSessions.remove(oldKey) != nil {
            observedLivePlanSessions.insert(newKey)
        }
        if let seenSeq = lastMarkedSeenSeqByAgent.removeValue(forKey: oldKey) {
            lastMarkedSeenSeqByAgent[newKey] = max(lastMarkedSeenSeqByAgent[newKey] ?? 0, seenSeq)
        }
        if let maxPromptSeq = maxSeenUserPromptSeqByAgentKey.removeValue(forKey: oldKey) {
            maxSeenUserPromptSeqByAgentKey[newKey] = max(maxSeenUserPromptSeqByAgentKey[newKey] ?? 0, maxPromptSeq)
        }
        if let serverQueueIds = seenServerQueueIdsByAgentKey.removeValue(forKey: oldKey) {
            seenServerQueueIdsByAgentKey[newKey] = (seenServerQueueIdsByAgentKey[newKey] ?? []).union(serverQueueIds)
        }
        if let oldStageScope = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: oldAgentId) {
            stageState.evictCachedSession(scopeKey: oldStageScope)
        }

        selectedAgentId = newAgentId
        let nextScope = currentComposerScopeKey()
        let oldDraftScope = "agent::\(hostId)::\(oldAgentId)"
        for candidatePrev in Set([prevScope, oldDraftScope]) where !candidatePrev.isEmpty && candidatePrev != nextScope {
            if let pendingDraft = composerDraftsByScope.removeValue(forKey: candidatePrev),
               composerDraftsByScope[nextScope] == nil {
                composerDraftsByScope[nextScope] = pendingDraft
            }
        }
        activeComposerScopeKey = nextScope
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
        composerState.activateSqliteDraftScope(
            hostId: hostId,
            agentId: newAgentId,
            draftWorkspaceId: draftWorkspaceId,
            draftCwd: activeCwd,
            store: self
        )
        sidePanelScopeStore.setActiveScope(hostId: hostId, agentId: newAgentId)
        UserDefaults.standard.set(newAgentId, forKey: Self.lastSelectedAgentIdDefaultsKey)

        agentStageScopeKey = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: newAgentId)
        pendingTimelineRefreshWorkItem?.cancel()
        pendingTimelineRefreshWorkItem = nil
        pendingCoalescedStageForceFull = false
        isStageFetchInFlight = false
        hasPendingStageFetch = false
        pendingFullStageFetch = false
        stageFetchEpoch &+= 1

        if let core {
            coreWriteQueue.async {
                core.openAgentTimeline(hostId: hostId, agentId: newAgentId)
            }
        }
        reloadAgentStage(hostId: hostId, agentId: newAgentId, forceFull: true)
        refreshContextOccupancy(force: true)
    }

    func applyReloadedHostDetail(
        hostId: String, detail: FfiHostDetail, didChange: Bool, currentDidChange: Bool, activeScheduleCount: Int
    ) {
        #if DEBUG
        OrbitPerfProbe.shared.record(event: "apply_host_detail", detail: [
            "host_id": hostId,
            "agents": detail.agents.count
        ])
        #endif
        let needsSelectedHostBootstrap: Bool = {
            guard selectedHostId == hostId else { return false }
            if activeCwd == "~" || activeCwd.isEmpty { return true }
            if autoSelectLatestAgentOnLoad && selectedAgentId == nil && !detail.agents.isEmpty { return true }
            if selectedModel == nil && selectedEffort == nil { return true }
            if isDraftNewSession {
                if !detail.host.availableProviders.isEmpty,
                   !detail.host.availableProviders.contains(selectedProvider) {
                    return true
                }
                if !hasUserCustomizedDraftModel,
                   !hasSyncedLiveCatalogDefault,
                   detail.providerCatalogs.contains(where: { $0.provider == selectedProvider && !$0.models.isEmpty }) {
                    return true
                }
            } else if pendingLaunchPadDiff && selectedAgentId != nil {
                return true
            }
            if terminalScreen == nil && !detail.terminals.isEmpty && activeSheet?.isPty == true {
                return true
            }
            return false
        }()
        if !didChange,
           !currentDidChange,
           !needsSelectedHostBootstrap,
           detail.replacedOptimisticAgents.isEmpty,
           pendingRestoreAgentId == nil {
            #if DEBUG
            if debugSelectAgentId == nil {
                return
            }
            #else
            return
            #endif
        }
        if didChange {
            let oldEvents = hostDetailsByHostId[hostId]?.workspaceEvents ?? [:]
            for workspaceId in Set(oldEvents.keys).union(detail.workspaceEvents.keys)
                where oldEvents[workspaceId] != detail.workspaceEvents[workspaceId] {
                let key = WorkspaceEventsKey(hostId: hostId, workspaceId: workspaceId)
                let events = detail.workspaceEvents[workspaceId] ?? workspaceEventsCache[key] ?? []
                let allPeersIdle = Self.areWorkspacePeersIdle(agents: detail.agents, workspaceId: workspaceId)
                workspaceConflictCounts[key] = Self.activeWorkspaceConflicts(
                    from: events,
                    allPeersIdle: allPeersIdle
                ).count
            }
            hostDetailsByHostId[hostId] = detail
        }
        trackHostDraftSyncConnectivity(hostId: hostId, card: detail.host)
        reconcileQueuedPromptsAgainstDrafts(hostId: hostId, agents: detail.agents)
        if activeScheduleCountsByHostId[hostId] != activeScheduleCount {
            activeScheduleCountsByHostId[hostId] = activeScheduleCount
            refreshCachedActiveScheduleCount()
        }
        var didRunTailSidebarAndDecisions = false
        defer {
            if didChange {
                if !didRunTailSidebarAndDecisions {
                    refreshSidebar()
                    refreshGlobalPendingDecisions()
                }
                syncLiveActivityFromFleetState()
            }
        }

        // Migrate queued prompts, running state, plan shelf, and composer drafts across optimistic -> permanent agent IDs
        var didMigrateComposerDrafts = false
        for (oldAid, newAid) in detail.replacedOptimisticAgents {
            let oldKey = "\(hostId)::\(oldAid)"
            let newKey = "\(hostId)::\(newAid)"
            if let queued = queuedPromptsByAgent.removeValue(forKey: oldKey), !queued.isEmpty {
                var existing = queuedPromptsByAgent[newKey] ?? []
                existing.append(contentsOf: queued)
                queuedPromptsByAgent[newKey] = existing
            }
            if let wasRun = lastKnownRunningByAgentKey.removeValue(forKey: oldKey) {
                lastKnownRunningByAgentKey[newKey] = wasRun
            }
            if let dismissedPlan = dismissedPlanVersionBySession.removeValue(forKey: oldKey),
               dismissedPlanVersionBySession[newKey] == nil {
                dismissedPlanVersionBySession[newKey] = dismissedPlan
            }
            if observedLivePlanSessions.remove(oldKey) != nil {
                observedLivePlanSessions.insert(newKey)
            }
            let oldDraftScope = "agent::\(hostId)::\(oldAid)"
            let newDraftScope = "agent::\(hostId)::\(newAid)"
            if let migratedDraft = composerDraftsByScope.removeValue(forKey: oldDraftScope) {
                if composerDraftsByScope[newDraftScope] == nil {
                    composerDraftsByScope[newDraftScope] = migratedDraft
                }
                didMigrateComposerDrafts = true
            }
        }

        // Invalidate cached seen-seq whenever the host reports an agent as unread
        for agent in detail.agents where agent.isUnread {
            lastMarkedSeenSeqByAgent.removeValue(forKey: "\(hostId)::\(agent.agentId)")
        }

        // Evaluate running -> settled transitions for background sessions with queued prompts
        for agent in detail.agents where !(hostId == selectedHostId && agent.agentId == selectedAgentId) {
            let busy = agent.isForegroundRunning || agent.isAwaitingPermission
            evaluateAgentQueueDrain(hostId: hostId, agentId: agent.agentId, isBusy: busy)
        }

        if selectedHostId == hostId {
            let previousCurrent = selectedHostDetail
            if currentDidChange { currentHostDetail = detail }
            if (previousCurrent?.activeTerminalId != detail.activeTerminalId
                || previousCurrent?.activeTerminalSlot != detail.activeTerminalSlot), activeSheet?.isPty == true {
                terminalState.setTerminalScreen(nil)
                scheduleCoalescedTerminalRefresh(hostId: hostId)
            }
            refreshStageProjection()
        }

        #if DEBUG
        if let debugAid = debugSelectAgentId,
           detail.agents.contains(where: { $0.agentId == debugAid && $0.archivedAtRfc3339 == nil }) {
            debugSelectAgentId = nil
            pendingRestoreAgentId = nil
            if selectedHostId != hostId || selectedAgentId != debugAid {
                selectAgent(hostId: hostId, agentId: debugAid)
                return
            }
        }
        #endif

        guard selectedHostId == hostId else { return }

        // Restore the previous session if no explicit launch selection matched.
        if let pendingAid = pendingRestoreAgentId {
            pendingRestoreAgentId = nil
            if selectedAgentId == nil,
               detail.agents.contains(where: { $0.agentId == pendingAid && $0.archivedAtRfc3339 == nil }) {
                selectAgent(hostId: hostId, agentId: pendingAid)
                return
            }
        }

        // Advance active thread's seen cursor if currently viewing it
        if let currentAid = selectedAgentId, !isDraftNewSession,
           let ag = detail.agents.first(where: { $0.agentId == currentAid }) {
            applyAuthoritativeAgentConfig(ag)
            if pendingLaunchPadDiff { updateActiveWorkspaceCwd(ag.cwd) }
            markAgentSeen(
                hostId: hostId,
                agentId: currentAid,
                seq: ag.latestSeq,
                force: ag.isUnread,
                refreshSidebarAfter: false
            )
        }

        // Seamlessly migrate optimistic agent ID when daemon assigns permanent ID
        if let currentAid = selectedAgentId,
           let replacementAid = detail.replacedOptimisticAgents[currentAid] {
            reconcileSelectedAgentId(hostId: hostId, from: currentAid, to: replacementAid)
            didMigrateComposerDrafts = false
        }
        if didMigrateComposerDrafts {
            flushPersistedComposerDraftsNow()
        }

        // Sync default workspace CWD if unset or "~"
        if activeCwd == "~" || activeCwd.isEmpty {
            let prevCwd = activeCwd
            let prevDraftKey = "draft::\(hostId)::\(OrbitPathLogic.normalizePath(prevCwd))"
            if let firstPinned = projects.first(where: { $0.hostId == hostId })?.directories.first {
                updateActiveWorkspaceCwd(firstPinned)
            } else if let firstWs = detail.workspaces.first?.cwd {
                updateActiveWorkspaceCwd(firstWs)
            } else if let firstRepo = detail.discoveredProjects.first?.path {
                updateActiveWorkspaceCwd(firstRepo)
            }
            if isDraftNewSession && activeCwd != prevCwd {
                let nextKey = currentComposerScopeKey()
                if hasComposerPayload {
                    composerDraftsByScope.removeValue(forKey: prevDraftKey)
                    activeComposerScopeKey = nextKey
                    saveCurrentComposerDraft()
                    flushPersistedComposerDraftsNow()
                } else {
                    if let migratedTildeDraft = composerDraftsByScope.removeValue(forKey: prevDraftKey),
                       composerDraftsByScope[nextKey] == nil {
                        composerDraftsByScope[nextKey] = migratedTildeDraft
                        flushPersistedComposerDraftsNow()
                    }
                    restoreComposerDraftForCurrentScope()
                }
                hydrateRemoteSyncedComposerDraft(hostId: hostId, agentId: nil)
            }
        }

        observeActiveAgentOccupancySignals()

        // Ensure selectedProvider defaults to an available provider on host when in draft mode
        if isDraftNewSession, !detail.host.availableProviders.isEmpty,
           !detail.host.availableProviders.contains(selectedProvider),
           let firstAvailable = detail.host.availableProviders.first {
            selectedProvider = firstAvailable
            hasSyncedLiveCatalogDefault = detail.providerCatalogs.contains {
                $0.provider == firstAvailable && !$0.models.isEmpty
            }
            syncDefaultModelAndEffort(for: firstAvailable)
        } else {
            let hasLiveCatalogForSelected = detail.providerCatalogs.contains {
                $0.provider == selectedProvider && !$0.models.isEmpty
            }
            if (selectedModel == nil && selectedEffort == nil)
                || (isDraftNewSession && !hasUserCustomizedDraftModel && hasLiveCatalogForSelected && !hasSyncedLiveCatalogDefault) {
                if isDraftNewSession && hasLiveCatalogForSelected {
                    hasSyncedLiveCatalogDefault = true
                }
                syncDefaultModelAndEffort(for: selectedProvider)
            }
        }

        if terminalScreen == nil, !detail.terminals.isEmpty, activeSheet?.isPty == true {
            scheduleCoalescedTerminalRefresh(hostId: hostId)
        }

        if autoSelectLatestAgentOnLoad, selectedAgentId == nil,
           let firstAgent = detail.agents.first(where: { !$0.isPersonalRouter }) {
            autoSelectLatestAgentOnLoad = false
            selectAgent(hostId: hostId, agentId: firstAgent.agentId)
        }

        if (isPadDiffInspectorVisible || activeSheet?.isGitDiff == true),
           (detail.host.connectionState == .onlineDirect || detail.host.connectionState == .onlineRelay),
           (gitReview == nil || !OrbitPathLogic.areCanonicalPathsEqual(gitReview?.cwd ?? "", activeCwd)) {
            refreshGitReview()
        }

        didRunTailSidebarAndDecisions = true
        refreshSidebar()
        refreshGlobalPendingDecisions()
        refreshPersonalAgentBriefingState()
        maybeOpenPendingLaunchPadDiff()
        scheduleRefreshResolvedModelSelection()
    }

    func syncDefaultModelAndEffort(for provider: FfiProviderKind) {
        let cat = catalog(for: provider)
        let defaultSpec = cat.configuredDefaultModel.flatMap { id in
            cat.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
        }
            ?? cat.models.first(where: { $0.isDefault })
            ?? cat.models.first
        selectedModel = defaultSpec?.id ?? cat.configuredDefaultModel
        selectedEffort = resolveSupportedEffortForModel(
            spec: defaultSpec,
            desired: nil,
            catalogDefault: cat.configuredDefaultEffort
        )
        scheduleRefreshResolvedModelSelection()
    }
}
