import AppKit
import Foundation

// MARK: - Fleet Navigation, Session Switching, Clipboard Staging & Core Session Controls

extension OrbitMacAppStore {
    public func refreshFleetAndActiveStage() async {
        guard let core = session?.core else { return }
        let selectedHostId = fleet.selectedHostId
        let capturedScope = activeScope
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await self.fleet.refreshOverview(core: core)
            }
            group.addTask { @MainActor in
                await self.fleet.refreshSidebar(core: core)
            }
            if let hid = selectedHostId {
                group.addTask { @MainActor in
                    await self.refreshAndReconcileHostDetail(hostId: hid, core: core)
                }
            }
            if let scope = capturedScope {
                group.addTask { @MainActor in
                    await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                        core.openAgentTimeline(hostId: scope.hostId, agentId: scope.agentId)
                    }
                    let canonical = self.resolvedCanonicalScope(for: scope)
                    guard self.activeScope == scope || self.activeScope == canonical else { return }
                    let targetScope = self.activeScope ?? canonical
                    let stageStore = self.stagePool.store(for: targetScope)
                    self.stagePool.pin(targetScope)
                    if self.activeStageStore !== stageStore {
                        self.activeStageStore = stageStore
                    }
                    await stageStore.refreshDelta(core: core)
                }
            }
        }
        let liveHostIds = Set(fleet.hosts.map(\.hostId))
        pruneRemovedHosts(keeping: liveHostIds)
        if capturedScope == nil,
           isDraftNewSession,
           composer.activeDraftKey.isEmpty,
           let resolvedHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId {
            let draftKey = OrbitComposerDomainStore.draftKey(hostId: resolvedHost, agentId: nil)
            await composer.switchScope(to: draftKey, core: core)
            hydrateComposerScopeStateAfterSwitch(forDraftKey: draftKey)
        }
        let remainingOnlineHostIds: [String] = {
            var seen = Set<String>()
            var ids: [String] = []
            for host in fleet.hosts {
                let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                guard isOnline,
                      !host.hostId.isEmpty,
                      host.hostId != selectedHostId,
                      seen.insert(host.hostId).inserted else {
                    continue
                }
                ids.append(host.hostId)
            }
            return ids
        }()
        await withTaskGroup(of: Void.self) { group in
            for hostId in remainingOnlineHostIds {
                group.addTask { @MainActor in
                    await self.refreshAndReconcileHostDetail(hostId: hostId, core: core, lane: .utility)
                }
            }
            group.addTask { @MainActor in
                await self.reconcileOnlineDraftSyncHosts(core: core)
            }
            group.addTask { @MainActor in
                await self.refreshPersonalAgentBriefing(openIfDiscovered: false)
            }
        }
        var touchedRefreshHostIds = Set(remainingOnlineHostIds)
        if let hid = selectedHostId, !hid.isEmpty {
            touchedRefreshHostIds.insert(hid)
        }
        if !touchedRefreshHostIds.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for hid in touchedRefreshHostIds {
                    group.addTask { @MainActor in
                        await self.syncHostWorkbenchProjections(forHostId: hid, core: core)
                    }
                }
            }
        }
        syncActiveWorkbenchSingletonsFromCaches()
        syncDerivedActiveState()
    }

    public func scheduleSidebarSearchRefresh() {
        sidebarSearchTask?.cancel()
        guard let core = session?.core else { return }
        sidebarSearchTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 150_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.session != nil else { return }
            await self.fleet.refreshSidebar(core: core)
        }
    }

    /// Ensures the containing project and curated/legacy workspace in `fleet.sidebar` are expanded
    /// so the selected conversation is visible in the sidebar, and bumps `sidebarScrollToSelectedNonce`.
    public func revealSessionInSidebar(
        hostId: String,
        agentId: String,
        persistExpansion: Bool = true
    ) {
        guard let sidebar = fleet.sidebar else { return }

        let isPromoted = sidebar.needsAttention.contains(where: {
            $0.hostId == hostId && $0.agent.agentId == agentId && $0.agent.archivedAtRfc3339 == nil
        }) || sidebar.pinnedConversations.contains(where: {
            $0.hostId == hostId && $0.agent.agentId == agentId && $0.agent.archivedAtRfc3339 == nil
        })
        if isPromoted {
            sidebarScrollToSelectedNonce &+= 1
            return
        }

        var projectIdsToExpand: [String: Bool] = [:]
        var workspaceIdsToExpand: [String: Bool] = [:]

        for project in sidebar.projects where project.hostId == hostId {
            var foundInProject = project.conversations.contains(where: { $0.agent.agentId == agentId })
                || project.unclassifiedConversations.contains(where: { $0.agent.agentId == agentId })
            for workspace in project.workspaces {
                if workspace.conversations.contains(where: { $0.agent.agentId == agentId }) {
                    foundInProject = true
                    if workspace.isCurated,
                       !sidebarPrefs.expandedWorkspaceIds.contains(workspace.workspaceId) {
                        sidebarPrefs.expandedWorkspaceIds.insert(workspace.workspaceId)
                    }
                    if collapsedWorkspaceIds.contains(workspace.workspaceId) {
                        collapsedWorkspaceIds.remove(workspace.workspaceId)
                        workspaceIdsToExpand[workspace.workspaceId] = false
                    }
                }
            }
            if foundInProject {
                if collapsedProjectIds.contains(project.id) {
                    collapsedProjectIds.remove(project.id)
                    projectIdsToExpand[project.id] = false
                }
                break
            }
        }

        sidebarScrollToSelectedNonce &+= 1

        if persistExpansion,
           (!projectIdsToExpand.isEmpty || !workspaceIdsToExpand.isEmpty) {
            let patch = FfiClientUiPreferencesPatch(
                collapsedProjectIds: projectIdsToExpand.isEmpty ? nil : projectIdsToExpand,
                collapsedWorkspaceIds: workspaceIdsToExpand.isEmpty ? nil : workspaceIdsToExpand
            )
            enqueueUiPreferencesWrite(patch: patch, refreshSidebarAfter: false)
        }
    }

    func resolvedFleetAgentCard(hostId: String, agentId: String) -> FfiAgentCard? {
        if let agent = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId }) {
            return agent
        }
        if let sidebar = fleet.sidebar {
            if let item = sidebar.needsAttention.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }) {
                return item.agent
            }
            if let item = sidebar.pinnedConversations.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }) {
                return item.agent
            }
            for project in sidebar.projects where project.hostId == hostId {
                if let item = project.conversations.first(where: { $0.agent.agentId == agentId }) {
                    return item.agent
                }
                if let item = project.unclassifiedConversations.first(where: { $0.agent.agentId == agentId }) {
                    return item.agent
                }
                for ws in project.workspaces {
                    if let item = ws.conversations.first(where: { $0.agent.agentId == agentId }) {
                        return item.agent
                    }
                }
            }
        }
        return nil
    }

    func resolvedConversationCwd(hostId: String, agentId: String) -> String? {
        if let agent = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId }),
           !agent.cwd.isEmpty {
            return agent.cwd
        }
        if let sidebar = fleet.sidebar {
            if let item = sidebar.needsAttention.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.cwd.isEmpty {
                return item.agent.cwd
            }
            if let item = sidebar.pinnedConversations.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.cwd.isEmpty {
                return item.agent.cwd
            }
            for project in sidebar.projects where project.hostId == hostId {
                if let item = project.conversations.first(where: { $0.agent.agentId == agentId }),
                   !item.agent.cwd.isEmpty {
                    return item.agent.cwd
                }
                for ws in project.workspaces {
                    if let item = ws.conversations.first(where: { $0.agent.agentId == agentId }),
                       !item.agent.cwd.isEmpty {
                        return item.agent.cwd
                    }
                }
            }
        }
        return nil
    }

    func resolvedConversationWorkspaceId(hostId: String, agentId: String) -> String? {
        if let wsId = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId })?.workspaceId,
           !wsId.isEmpty {
            return wsId
        }
        if let sidebar = fleet.sidebar {
            if let item = sidebar.needsAttention.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.workspaceId.isEmpty {
                return item.agent.workspaceId
            }
            if let item = sidebar.pinnedConversations.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.workspaceId.isEmpty {
                return item.agent.workspaceId
            }
            for project in sidebar.projects where project.hostId == hostId {
                for ws in project.workspaces {
                    if ws.conversations.contains(where: { $0.agent.agentId == agentId }), !ws.workspaceId.isEmpty {
                        return ws.workspaceId
                    }
                }
                if let item = project.conversations.first(where: { $0.agent.agentId == agentId }),
                   !item.agent.workspaceId.isEmpty {
                    return item.agent.workspaceId
                }
                if let item = project.unclassifiedConversations.first(where: { $0.agent.agentId == agentId }),
                   !item.agent.workspaceId.isEmpty {
                    return item.agent.workspaceId
                }
            }
        }
        return nil
    }

    public func selectSession(hostId: String, agentId: String, revealInSidebar: Bool = true) {
        let rawScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard rawScope.isValid else { return }
        let nextScope = resolvedCanonicalScope(for: rawScope)
        let resolvedAgentId = nextScope.agentId

        hoverPrewarmTask?.cancel()
        hoverPrewarmTask = nil
        hoverPrewarmScope = nil

        if !resolvedAgentId.hasPrefix("opt_") {
            windowPreferences?.saveLastSelectedSession(hostId: hostId, agentId: resolvedAgentId)
        }

        if let workspaceId = resolvedConversationWorkspaceId(hostId: hostId, agentId: resolvedAgentId),
           !workspaceId.isEmpty {
            let wsKey = "\(hostId)::\(workspaceId)"
            if ui.lastSelectedAgentByWorkspace[wsKey] != resolvedAgentId {
                ui.lastSelectedAgentByWorkspace[wsKey] = resolvedAgentId
            }
        }

        if workspacePanel == .conversation, !isDraftNewSession, activeScope == nextScope {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            if revealInSidebar {
                revealSessionInSidebar(hostId: hostId, agentId: resolvedAgentId, persistExpansion: false)
            }
            if activeStageStore == nil {
                let reattached = stagePool.store(for: nextScope)
                stagePool.pin(nextScope)
                activeStageStore = reattached
            }
            // Re-clicking an already-selected conversation should still clear any lingering
            // completed/manual-unread state instead of returning early silently.
            markScopeReadImmediately(
                hostId: hostId,
                agentId: resolvedAgentId,
                latestSeqHint: activeStageStore?.latestSeq ?? 0,
                force: manualUnreadSuppressedAutoReadScopes[nextScope] != nil
                    || resolvedFleetAgentCard(hostId: hostId, agentId: resolvedAgentId)?.isUnread == true
                    || resolvedFleetAgentCard(hostId: hostId, agentId: resolvedAgentId)?.attentionLabel?.lowercased() == "finished"
            )
            if let existing = activeStageStore,
               !existing.isHydrating,
               (existing.stage == nil || existing.needsRefresh),
               let core = session?.core {
                Task { @MainActor [weak self] in
                    await existing.refreshDelta(core: core)
                    self?.syncDerivedActiveState(includeFleetWideAggregates: false)
                }
            }
            return
        }

        let prevScope = activeScope
        let prevHostId = fleet.selectedHostId
        let prevCwd = activeCwd
        let nextKnownCwd = resolvedConversationCwd(hostId: hostId, agentId: resolvedAgentId)

        // Flush read watermark for the session we are leaving so a turn that finished while the
        // user was actively viewing it never pops its blue dot back up on switch-away.
        if let prevScope, prevScope != nextScope, !isDraftNewSession, workspacePanel == .conversation {
            markActiveScopeReadOnExitIfEligible(prevScope)
        }

        if workspacePanel != .conversation { workspacePanel = .conversation }
        if isDraftNewSession { isDraftNewSession = false }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        fleet.selectSession(hostId: hostId, agentId: resolvedAgentId, cwd: nextKnownCwd)
        if let prevScope, prevScope != nextScope {
            stagePool.unpin(prevScope)
            if !stagePool.isPinned(prevScope) {
                stagePool.existingStoreUntracked(for: prevScope)?.invalidateScopeGeneration()
            }
        }
        let stageStore = stagePool.store(for: nextScope)
        stageStore.prepareForReattach(
            latestKnownAgentCard: resolvedFleetAgentCard(hostId: hostId, agentId: resolvedAgentId)
        )
        stagePool.pin(nextScope)
        if activeStageStore !== stageStore {
            activeStageStore = stageStore
        }
        lastObservedActiveStagePermissionCount = stageStore.pendingPermissions.count
        sidePanel.setActiveScope(hostId: hostId, agentId: resolvedAgentId)
        if revealInSidebar {
            revealSessionInSidebar(hostId: hostId, agentId: resolvedAgentId)
        }

        let sameRepo = (prevHostId == hostId)
            && (nextKnownCwd != nil)
            && OrbitPathLogic.areCanonicalPathsEqual(prevCwd, nextKnownCwd ?? "")
        if !sameRepo {
            if activeGitReview != nil { activeGitReview = nil }
            if !activeWorkspaceFiles.isEmpty {
                activeWorkspaceFiles = []
                workspaceFilesVersion &+= 1
            }
            workspaceFilesLoadedKey = nil
            workspaceFilesLoadingKey = nil
        }
        if activeFilePreview != nil || activeFilePreviewPath != nil {
            clearFilePreview()
        }
        syncActiveWorkbenchSingletonsFromCaches()
        syncLegacySideQuestionMirrorForActiveScope()
        syncDerivedActiveState(includeFleetWideAggregates: false)
        NotificationCenter.default.post(name: Self.stageContextDidChangeNotification, object: self)

        selectSessionTask?.cancel()
        let targetDraftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: resolvedAgentId)
        guard let core = session?.core else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.composer.switchScope(to: targetDraftKey, core: nil)
                self.hydrateComposerScopeStateAfterSwitch(forDraftKey: targetDraftKey)
            }
            return
        }
        // Mark the newly selected conversation read IMMEDIATELY (outside the cancellable
        // `selectSessionTask` / `openAndRefreshDelta` chain) when it actually has unread state or
        // clearable attention so fast switching never leaves a blue dot behind, while skipping
        // redundant `markAgentRead` RPCs + `refreshSidebar` storms on already-read conversations.
        let targetCard = resolvedFleetAgentCard(hostId: hostId, agentId: resolvedAgentId)
        let targetAttention = targetCard?.attentionLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let shouldForceReadOnSwitch = manualUnreadSuppressedAutoReadScopes[nextScope] != nil
            || targetCard == nil
            || targetCard?.isUnread == true
            || targetAttention == "finished"
            || targetAttention == "manual_unread"
            || targetAttention == "error"
        markScopeReadImmediately(
            hostId: hostId,
            agentId: resolvedAgentId,
            latestSeqHint: stageStore.latestSeq,
            force: shouldForceReadOnSwitch
        )
        let shouldConnectHost = fleet.hosts.first(where: { $0.hostId == hostId })?.connectionState == .disconnected
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var timelineReady = false
            await withTaskGroup(of: Bool.self) { group in
                group.addTask { @MainActor in
                    await self.composer.switchScope(to: targetDraftKey, core: core)
                    guard !Task.isCancelled,
                          self.activeScope == nextScope || self.activeScope == self.resolvedCanonicalScope(for: nextScope) else {
                        return false
                    }
                    self.hydrateComposerScopeStateAfterSwitch(forDraftKey: self.composer.activeDraftKey)
                    return false
                }
                group.addTask { @MainActor in
                    let effectiveScope = self.resolvedCanonicalScope(for: nextScope)
                    guard self.activeScope == nextScope || self.activeScope == effectiveScope else { return false }
                    let targetStageStore = self.stagePool.store(for: effectiveScope)
                    await targetStageStore.openAndRefreshDelta(
                        core: core,
                        shouldConnectHost: shouldConnectHost
                    )
                    return !Task.isCancelled && (self.activeScope == nextScope || self.activeScope == effectiveScope)
                }
                for await result in group {
                    if result { timelineReady = true }
                }
            }
            let effectiveScope = self.resolvedCanonicalScope(for: nextScope)
            guard timelineReady, !Task.isCancelled,
                  self.activeScope == nextScope || self.activeScope == effectiveScope else { return }
            self.syncDerivedActiveState(includeFleetWideAggregates: false)

            let needsHostDetailRefresh = shouldConnectHost || self.fleet.hostDetailsById[hostId] == nil
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    await self.pullAndApplySingleSyncedComposerDraft(
                        hostId: hostId,
                        scopeKey: effectiveScope.agentId,
                        core: core
                    )
                }
                if needsHostDetailRefresh {
                    group.addTask { @MainActor in
                        await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                    }
                }
                group.addTask { @MainActor in
                    // Follow up after delta hydration only if newer events arrived since the
                    // immediate mark-read dispatched on click.
                    let latestAfterOpen = max(
                        self.stagePool.existingStore(for: effectiveScope)?.latestSeq ?? 0,
                        self.resolvedFleetAgentCard(hostId: hostId, agentId: effectiveScope.agentId)?.latestSeq ?? 0
                    )
                    self.markScopeReadImmediately(
                        hostId: hostId,
                        agentId: effectiveScope.agentId,
                        latestSeqHint: latestAfterOpen,
                        force: false
                    )
                }
            }
            let latestScope = self.resolvedCanonicalScope(for: effectiveScope)
            guard !Task.isCancelled, self.activeScope == latestScope else { return }
            if needsHostDetailRefresh || self.sidePanel.isOpen {
                await self.syncHostWorkbenchProjections(forHostId: hostId, core: core)
                guard !Task.isCancelled, self.activeScope == latestScope else { return }
                self.syncActiveWorkbenchSingletonsFromCaches()
            }
            if let workspaceId = self.resolvedConversationWorkspaceId(hostId: hostId, agentId: latestScope.agentId),
               !workspaceId.isEmpty {
                let wsKey = "\(hostId)::\(workspaceId)"
                if self.ui.lastSelectedAgentByWorkspace[wsKey] != latestScope.agentId {
                    self.ui.lastSelectedAgentByWorkspace[wsKey] = latestScope.agentId
                }
            }
            if needsHostDetailRefresh {
                self.syncDerivedActiveState(includeFleetWideAggregates: true)
            }

            if self.sidePanel.isOpen && self.activeScope == latestScope {
                await self.refreshActiveInspectorContent()
            } else if self.activeScope == latestScope,
                      let normCwd = Self.validNonHomeCwd(self.activeCwd) {
                let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
                let preferStaged = self.workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
                if let review: FfiGitReview = await OrbitCoreExecutor.shared.runCancellable(lane: .utility, {
                    let cached = core.gitReviewForMode(hostId: hostId, cwd: normCwd, path: nil, staged: preferStaged)
                    if cached.statusRevision == 0 {
                        core.fetchGitStatus(hostId: hostId, cwd: normCwd)
                    }
                    return cached
                }), !Task.isCancelled, self.activeScope == latestScope {
                    let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                        hostId: hostId,
                        cwd: normCwd,
                        staged: preferStaged
                    )
                    self.workbench.setGitReview(review, forModeKey: modeKey)
                    if self.workbench.gitReviewPhaseByKey[modeKey] != .loaded {
                        self.workbench.gitReviewPhaseByKey[modeKey] = .loaded
                    }
                    if self.activeGitReview != review {
                        self.activeGitReview = review
                    }
                    self.syncDerivedActiveState(includeFleetWideAggregates: false)
                }
            }
        }
    }

    // MARK: - Passive Hover, Pointer-Down & Post-Bootstrap Stage Prewarming

    /// Schedules a gentle 70ms-debounced `.utility` prewarm when the pointer dwells over an
    /// unselected sidebar row so rapidly sweeping across rows fires zero wasted FFI work while
    /// deliberate clicks land on an already-hydrated `OrbitStageStore`.
    public func scheduleHoverPrewarm(hostId: String, agentId: String) {
        let rawScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard rawScope.isValid, !agentId.hasPrefix("opt_") else { return }
        let scope = resolvedCanonicalScope(for: rawScope)
        guard activeScope != scope, session?.core != nil else { return }
        if let existing = stagePool.existingStoreUntracked(for: scope),
           existing.hasLoadedStage && !existing.needsRefresh {
            return
        }
        if hoverPrewarmScope == scope, hoverPrewarmTask != nil {
            return
        }
        hoverPrewarmTask?.cancel()
        hoverPrewarmScope = scope
        let capturedGen = sessionGeneration
        hoverPrewarmTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 70_000_000)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.sessionGeneration == capturedGen,
                  self.hoverPrewarmScope == scope else {
                return
            }
            self.hoverPrewarmTask = nil
            self.hoverPrewarmScope = nil
            self.prewarmSession(hostId: scope.hostId, agentId: scope.agentId)
        }
    }

    public func cancelHoverPrewarm(hostId: String, agentId: String) {
        let rawScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let scope = resolvedCanonicalScope(for: rawScope)
        if hoverPrewarmScope == scope || hoverPrewarmScope == rawScope {
            hoverPrewarmTask?.cancel()
            hoverPrewarmTask = nil
            hoverPrewarmScope = nil
        }
    }

    /// Passively warms local SQLite replica, Rust `stage_cache`, and Swift `stagePool` for
    /// `(hostId, agentId)` without mutating `active_timeline_agent_id` or blocking interactive
    /// streaming. Hover prewarm uses `.utility`; pointer-down intent uses `.userInitiated` so
    /// clicking never stalls behind `.utility` backlog and `openAndRefreshDelta` adopts the result.
    public func prewarmSession(hostId: String, agentId: String, lane: OrbitCoreLane = .utility) {
        let rawScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard rawScope.isValid, !agentId.hasPrefix("opt_") else { return }
        let scope = resolvedCanonicalScope(for: rawScope)
        guard activeScope != scope,
              let core = session?.core else {
            return
        }
        if inFlightPrewarmScopes.contains(scope) {
            let existingLane = inFlightPrewarmLanes[scope] ?? .utility
            // Allow an explicit `mouseDown` `.userInitiated` prewarm to overtake a queued `.utility` hover prewarm.
            guard lane != .utility && existingLane == .utility else {
                return
            }
        }
        if let existing = stagePool.existingStoreUntracked(for: scope),
           existing.hasLoadedStage && !existing.needsRefresh {
            return
        }
        inFlightPrewarmScopes.insert(scope)
        inFlightPrewarmLanes[scope] = lane
        let capturedGen = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightPrewarmLanes[scope] == lane {
                    self.inFlightPrewarmScopes.remove(scope)
                    self.inFlightPrewarmLanes.removeValue(forKey: scope)
                }
            }
            guard self.session != nil,
                  self.sessionGeneration == capturedGen,
                  self.activeScope != scope else {
                return
            }
            let targetStore = self.stagePool.store(for: scope)
            let canUpgradeUtilityPrewarm = lane != .utility && !targetStore.hasLoadedStage
            guard (!targetStore.isHydrating || canUpgradeUtilityPrewarm),
                  (!targetStore.hasLoadedStage || targetStore.needsRefresh) else {
                return
            }
            await targetStore.refreshDelta(core: core, lane: lane)
        }
    }

    /// Collects up to `limit` top visible non-active sidebar conversations (`Needs Attention` ->
    /// `Pinned` -> top project conversations) for gentle post-bootstrap `.utility` prewarming.
    func topPrewarmCandidateScopes(limit: Int = 4) -> [OrbitSessionScopeKey] {
        guard limit > 0, let sidebar = fleet.sidebar else { return [] }
        var seen = Set<OrbitSessionScopeKey>()
        if let activeScope {
            seen.insert(activeScope)
        }
        var out: [OrbitSessionScopeKey] = []
        out.reserveCapacity(limit)

        func consider(_ conv: FfiSidebarConversation) {
            guard out.count < limit,
                  OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent),
                  !conv.agent.agentId.hasPrefix("opt_") else {
                return
            }
            let scope = resolvedCanonicalScope(
                for: OrbitSessionScopeKey(hostId: conv.hostId, agentId: conv.agent.agentId)
            )
            guard scope.isValid, seen.insert(scope).inserted else { return }
            if let existing = stagePool.existingStoreUntracked(for: scope),
               existing.hasLoadedStage && !existing.needsRefresh {
                return
            }
            out.append(scope)
        }

        for conv in sidebar.needsAttention { consider(conv) }
        for conv in sidebar.pinnedConversations { consider(conv) }
        for project in sidebar.projects {
            if out.count >= limit { break }
            for conv in project.unclassifiedConversations { consider(conv) }
            for ws in project.workspaces {
                for conv in ws.conversations { consider(conv) }
            }
            for conv in project.conversations { consider(conv) }
        }
        return out
    }

    func scheduleInitialSidebarPrewarm() {
        bootPrewarmTask?.cancel()
        guard session?.core != nil else { return }
        let capturedGen = sessionGeneration
        bootPrewarmTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.session != nil,
                  self.sessionGeneration == capturedGen,
                  let core = self.session?.core else {
                return
            }
            let candidates = self.topPrewarmCandidateScopes(limit: 2)
            for scope in candidates {
                guard !Task.isCancelled,
                      self.session != nil,
                      self.sessionGeneration == capturedGen else {
                    return
                }
                guard self.activeScope != scope,
                      !self.inFlightPrewarmScopes.contains(scope) else {
                    continue
                }
                let targetStore = self.stagePool.store(for: scope)
                if !targetStore.isHydrating && (!targetStore.hasLoadedStage || targetStore.needsRefresh) {
                    self.inFlightPrewarmScopes.insert(scope)
                    self.inFlightPrewarmLanes[scope] = .utility
                    defer {
                        if self.inFlightPrewarmLanes[scope] == .utility {
                            self.inFlightPrewarmScopes.remove(scope)
                            self.inFlightPrewarmLanes.removeValue(forKey: scope)
                        }
                    }
                    await targetStore.refreshDelta(core: core, lane: .utility)
                }
                do {
                    try await Task.sleep(nanoseconds: 40_000_000)
                } catch {
                    return
                }
            }
            self.bootPrewarmTask = nil
        }
    }

    public func ensureWorkspaceFilesLoaded(force: Bool = false) {
        let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        requestWorkspaceFiles(hostId: hostId, cwd: activeCwd, force: force)
    }

    public func selectHost(_ hostId: String) {
        if let prevScope = activeScope {
            if !isDraftNewSession, workspacePanel == .conversation {
                markActiveScopeReadOnExitIfEligible(prevScope)
            }
            stagePool.unpin(prevScope)
        }
        selectSessionTask?.cancel()
        fleet.selectSession(hostId: hostId, agentId: nil)
        activeStageStore = nil
        if !hostId.isEmpty {
            let draftScope = sidePanel.draftScopeKey(hostId: hostId)
            sidePanel.setActiveScope(hostId: draftScope.hostId, agentId: draftScope.agentId)
        } else {
            sidePanel.setActiveScope(hostId: nil, agentId: nil)
        }
        syncActiveWorkbenchSingletonsFromCaches()
        syncLegacySideQuestionMirrorForActiveScope()
        syncDerivedActiveState()
        NotificationCenter.default.post(name: Self.stageContextDidChangeNotification, object: self)

        let targetDraftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: nil)
        let core = session?.core
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.composer.switchScope(to: targetDraftKey, core: core)
            guard !Task.isCancelled else { return }
            self.hydrateComposerScopeStateAfterSwitch(forDraftKey: targetDraftKey)
            guard let core, self.session != nil else { return }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                }
                group.addTask { @MainActor in
                    await self.fleet.refreshSidebar(core: core)
                }
            }
            guard !Task.isCancelled, self.session != nil else { return }
            self.syncDerivedActiveState()
        }
    }

    private func isHiddenEmptyDraftTarget(hostId: String?, cwd: String) -> Bool {
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty else {
            return false
        }
        let norm = OrbitProjectMatcher.normalizeProjectPath(cwd)
        if norm.isEmpty || norm == "~" || norm == "/" {
            return false
        }
        let candidates = OrbitMacSidebarPresentation.projectHiddenKeyCandidates(
            hostId: hid,
            primaryCwd: norm
        )
        var matchedHiddenDir: String? = !sidebarPrefs.hiddenProjectKeys.isDisjoint(with: candidates)
            ? norm
            : nil
        if matchedHiddenDir == nil {
            let hostPrefix = "\(hid)::"
            let projPrefix = "proj:\(hid)::"
            for key in sidebarPrefs.hiddenProjectKeys {
                let dirPart: String?
                if key.hasPrefix(hostPrefix) {
                    dirPart = String(key.dropFirst(hostPrefix.count))
                } else if key.hasPrefix(projPrefix) {
                    dirPart = String(key.dropFirst(projPrefix.count))
                } else {
                    dirPart = nil
                }
                if let dirPart,
                   !dirPart.isEmpty,
                   dirPart != "~",
                   dirPart != "/",
                   OrbitMacSidebarPresentation.matchesProjectDirectories([dirPart], cwd: norm) {
                    matchedHiddenDir = dirPart
                    break
                }
            }
        }
        guard let matchedHiddenDir else {
            return false
        }
        let checkDirs = matchedHiddenDir == norm ? [norm] : [matchedHiddenDir, norm]
        if (fleet.overview?.projects ?? []).contains(where: { pinned in
            pinned.hostId == hid && pinned.directories.contains(where: { dir in
                OrbitMacSidebarPresentation.matchesProjectDirectories(checkDirs, cwd: dir)
                    || OrbitMacSidebarPresentation.matchesProjectDirectories([dir], cwd: norm)
            })
        }) {
            return false
        }
        if let detail = fleet.hostDetailsById[hid] {
            if detail.agents.contains(where: { ag in
                OrbitMacSidebarPresentation.isVisibleSidebarCard(ag)
                    && OrbitMacSidebarPresentation.matchesProjectDirectories(checkDirs, cwd: ag.cwd)
            }) {
                return false
            }
            if detail.workspaces.contains(where: { ws in
                ws.isCurated
                    && ws.archivedAtRfc3339 == nil
                    && !ws.background
                    && OrbitMacSidebarPresentation.matchesProjectDirectories(
                        checkDirs,
                        cwd: ws.projectRoot ?? ws.sourceCwd ?? ws.cwd
                    )
            }) {
                return false
            }
        }
        return true
    }

    private func resolveFallbackNonHiddenDraftCwd(forHostId hostId: String?) -> String {
        guard let hid = hostId, !hid.isEmpty else { return "~" }
        if let visibleProj = (fleet.sidebar?.projects ?? []).first(where: { proj in
            proj.hostId == hid
                && !proj.isHomeWorkspace
                && !isHiddenEmptyDraftTarget(hostId: hid, cwd: proj.primaryCwd)
        }) {
            return visibleProj.primaryCwd
        }
        if let pinnedProj = (fleet.overview?.projects ?? []).first(where: { $0.hostId == hid }),
           let firstDir = pinnedProj.directories.first,
           !firstDir.isEmpty {
            return firstDir
        }
        if let detail = fleet.hostDetailsById[hid] {
            if let dp = detail.discoveredProjects.first(where: { item in
                let norm = OrbitProjectMatcher.normalizeProjectPath(item.path)
                return norm != "~"
                    && norm != "/"
                    && !norm.contains("/worktrees/")
                    && !isHiddenEmptyDraftTarget(hostId: hid, cwd: item.path)
            }) {
                return dp.path
            }
        }
        return "~"
    }

    public func startNewSessionDraft(
        hostId: String? = nil,
        cwd: String? = nil,
        initialDraftText: String? = nil,
        initialSlashDirective: OrbitSlashDirectiveKind? = nil
    ) {
        let resolvedHost = hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        let explicitCwd = (cwd?.isEmpty == false) ? cwd : nil
        let resolvedCwd: String = {
            if let explicitCwd {
                return explicitCwd
            }
            if isHiddenEmptyDraftTarget(hostId: resolvedHost, cwd: draftCwd) {
                return resolveFallbackNonHiddenDraftCwd(forHostId: resolvedHost)
            }
            return draftCwd
        }()
        if workspacePanel == .conversation,
           isDraftNewSession,
           fleet.selectedHostId == resolvedHost,
           draftCwd == resolvedCwd {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            return
        }

        let prevHostId = fleet.selectedHostId
        let prevCwd = activeCwd

        selectSessionTask?.cancel()
        if let prevScope = activeScope {
            if !isDraftNewSession, workspacePanel == .conversation {
                markActiveScopeReadOnExitIfEligible(prevScope)
            }
            stagePool.unpin(prevScope)
        }
        if workspacePanel != .conversation { workspacePanel = .conversation }
        if !isDraftNewSession { isDraftNewSession = true }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        if !resolvedCwd.isEmpty, draftCwd != resolvedCwd {
            draftCwd = resolvedCwd
        }
        fleet.selectSession(hostId: resolvedHost, agentId: nil, cwd: draftCwd)
        activeStageStore = nil
        if let resolvedHost, !resolvedHost.isEmpty {
            let draftScope = sidePanel.draftScopeKey(hostId: resolvedHost)
            sidePanel.setActiveScope(hostId: draftScope.hostId, agentId: draftScope.agentId)
        } else {
            sidePanel.setActiveScope(hostId: nil, agentId: nil)
        }
        let sameWorkspace = (prevHostId == resolvedHost)
            && OrbitPathLogic.areCanonicalPathsEqual(prevCwd, draftCwd)
        if !sameWorkspace && (activeFilePreview != nil || activeFilePreviewPath != nil) {
            clearFilePreview()
        }
        syncActiveWorkbenchSingletonsFromCaches()
        syncLegacySideQuestionMirrorForActiveScope()
        syncDerivedActiveState()
        NotificationCenter.default.post(name: Self.stageContextDidChangeNotification, object: self)

        let draftKey = OrbitComposerDomainStore.draftKey(hostId: resolvedHost, agentId: nil)
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let core = self.session?.core
            await self.composer.switchScope(to: draftKey, core: core)
            guard !Task.isCancelled,
                  self.isDraftNewSession,
                  self.composer.activeDraftKey == draftKey else { return }
            self.hydrateComposerScopeStateAfterSwitch(forDraftKey: draftKey)
            if let core, let resolvedHost, !resolvedHost.isEmpty {
                Task.detached(priority: .utility) {
                    _ = try? core.refreshHostCapabilitiesJson(hostId: resolvedHost, force: false)
                }
                await self.pullAndApplySingleSyncedComposerDraft(
                    hostId: resolvedHost,
                    scopeKey: OrbitComposerDomainStore.newSessionWireScope,
                    core: core
                )
                guard !Task.isCancelled,
                      self.isDraftNewSession,
                      self.composer.activeDraftKey == draftKey else { return }
            }
            if let preserved = initialDraftText,
               !preserved.isEmpty,
               self.composer.text.isEmpty {
                self.composer.text = preserved
                if let directive = initialSlashDirective {
                    self.setComposerSlashDirective(directive)
                } else {
                    self.scheduleComposerDraftPersist()
                }
            }
        }
    }

    public func openAutomations() {
        if workspacePanel == .automations {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            return
        }
        if let prevScope = activeScope {
            if !isDraftNewSession, workspacePanel == .conversation {
                markActiveScopeReadOnExitIfEligible(prevScope)
            }
            stagePool.unpin(prevScope)
        }
        selectSessionTask?.cancel()
        workspacePanel = .automations
        if isDraftNewSession { isDraftNewSession = false }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        activeStageStore = nil
        syncDerivedActiveState()
        NotificationCenter.default.post(name: Self.stageContextDidChangeNotification, object: self)
        guard let core = session?.core else { return }
        let hostIds = fleet.hosts.map(\.hostId)
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self, self.session != nil else { return }
            await withTaskGroup(of: Void.self) { group in
                for hostId in hostIds {
                    group.addTask { @MainActor in
                        await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                    }
                }
            }
            self.syncDerivedActiveState()
        }
    }

    public func openPersonalAgent() {
        if let ref = resolvedPersonalAgentRef {
            selectSession(hostId: ref.hostId, agentId: ref.agentId)
            Task { @MainActor [weak self] in
                await self?.refreshPersonalAgentBriefing(openIfDiscovered: false)
            }
            return
        }
        if workspacePanel == .personalAgentOverview {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            return
        }
        if let prevScope = activeScope {
            if !isDraftNewSession, workspacePanel == .conversation {
                markActiveScopeReadOnExitIfEligible(prevScope)
            }
            stagePool.unpin(prevScope)
        }
        selectSessionTask?.cancel()
        workspacePanel = .personalAgentOverview
        if isDraftNewSession { isDraftNewSession = false }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        activeStageStore = nil
        syncDerivedActiveState()
        NotificationCenter.default.post(name: Self.stageContextDidChangeNotification, object: self)
        selectSessionTask = Task { @MainActor [weak self] in
            await self?.refreshPersonalAgentBriefing(openIfDiscovered: true)
        }
    }

    public func refreshPersonalAgentBriefing(openIfDiscovered: Bool = false) async {
        guard let core = session?.core else { return }
        briefingRefreshGeneration &+= 1
        let gen = briefingRefreshGeneration
        let primaryRouterHostId = sidebarPrefs.primaryRouterHostId
        let fetched: FfiPersonalAgentBriefing = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.personalAgentBriefing(primaryRouterHostId: primaryRouterHostId)
        }
        guard !Task.isCancelled, session != nil, briefingRefreshGeneration == gen else { return }
        if personalAgentBriefing != fetched {
            personalAgentBriefing = fetched
            syncDerivedActiveState()
        }
        if openIfDiscovered,
           workspacePanel == .personalAgentOverview,
           let ref = fetched.personalAgent {
            selectSession(hostId: ref.hostId, agentId: ref.agentId)
        }
    }

    // MARK: - Unified Read / Seen Watermark Synchronization

    /// Dispatches `markAgentRead` / `markAgentSeen` off-main on the `.localStore` fast lane so
    /// switching sidebar conversations quickly never cancels read-clearing behind `openAndRefreshDelta`.
    func markScopeReadImmediately(
        hostId: String,
        agentId: String,
        latestSeqHint: UInt64 = 0,
        force: Bool
    ) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty, !cleanAgent.hasPrefix("opt_") else { return }
        let scope = resolvedCanonicalScope(for: OrbitSessionScopeKey(hostId: cleanHost, agentId: cleanAgent))
        guard scope.isValid, !scope.agentId.hasPrefix("opt_") else { return }

        if force {
            manualUnreadSuppressedAutoReadScopes.removeValue(forKey: scope)
        }

        let card = resolvedFleetAgentCard(hostId: scope.hostId, agentId: scope.agentId)
        let stageLatest = stagePool.existingStoreUntracked(for: scope)?.latestSeq ?? 0
        let targetSeq = max(latestSeqHint, card?.latestSeq ?? 0, stageLatest)
        let knownSeenSeq = card?.seenSeq ?? 0
        let lastMarked: UInt64? = {
            if let existing = lastMarkedSeenSeqByScope[scope] {
                return max(existing, knownSeenSeq)
            }
            return knownSeenSeq > 0 ? knownSeenSeq : nil
        }()
        let attention = card?.attentionLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let needsAttentionClear = attention == "finished"
            || attention == "manual_unread"
            || (card?.isUnread == true)

        guard OrbitAgentLogic.shouldDispatchMarkAgentSeen(
            lastMarkedSeq: lastMarked,
            nextSeq: targetSeq,
            force: force || needsAttentionClear
        ) else {
            return
        }
        if targetSeq > 0 {
            lastMarkedSeenSeqByScope[scope] = max(lastMarked ?? 0, targetSeq)
        }
        guard let core = session?.core else { return }
        let useAuthoritativeRead = force || needsAttentionClear || targetSeq == 0
        let shouldRefreshSidebarAfterRead = useAuthoritativeRead && (
            needsAttentionClear
                || card == nil
                || (targetSeq > knownSeenSeq)
        )
        let targetHost = scope.hostId
        let targetAgent = scope.agentId
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                if useAuthoritativeRead {
                    core.markAgentRead(hostId: targetHost, agentId: targetAgent)
                } else {
                    core.markAgentSeen(hostId: targetHost, agentId: targetAgent, seq: targetSeq)
                }
            }
            guard let self, self.session != nil, shouldRefreshSidebarAfterRead else { return }
            await self.fleet.refreshSidebar(core: core)
        }
    }

    func markActiveScopeReadOnExitIfEligible(_ scope: OrbitSessionScopeKey) {
        guard scope.isValid,
              !scope.agentId.hasPrefix("opt_"),
              OrbitMacAppVisibilityState.shared.isVisible else {
            return
        }
        let card = resolvedFleetAgentCard(hostId: scope.hostId, agentId: scope.agentId)
        let attention = card?.attentionLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if attention == "manual_unread" {
            return
        }
        let currentLatest = max(
            card?.latestSeq ?? 0,
            stagePool.existingStoreUntracked(for: scope)?.latestSeq ?? 0
        )
        if let suppressedAtSeq = manualUnreadSuppressedAutoReadScopes[scope],
           currentLatest <= suppressedAtSeq {
            return
        }
        let shouldForceClear = attention == "finished" || (card?.isUnread == true)
        markScopeReadImmediately(
            hostId: scope.hostId,
            agentId: scope.agentId,
            latestSeqHint: currentLatest,
            force: shouldForceClear
        )
    }

    func markActiveVisibleSessionReadIfNeeded() {
        guard OrbitMacAppVisibilityState.shared.isVisible,
              workspacePanel == .conversation,
              !isDraftNewSession,
              let scope = activeScope,
              scope.isValid,
              !scope.agentId.hasPrefix("opt_") else {
            return
        }
        let card = resolvedFleetAgentCard(hostId: scope.hostId, agentId: scope.agentId)
        let attention = card?.attentionLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if attention == "manual_unread" {
            return
        }
        let currentLatest = max(
            card?.latestSeq ?? 0,
            activeStageStore?.latestSeq ?? 0
        )
        if let suppressedAtSeq = manualUnreadSuppressedAutoReadScopes[scope] {
            if currentLatest <= suppressedAtSeq {
                return
            }
            manualUnreadSuppressedAutoReadScopes.removeValue(forKey: scope)
        }
        let isFinished = attention == "finished"
        let hasNewSeq = currentLatest > (lastMarkedSeenSeqByScope[scope] ?? 0)
        guard isFinished || hasNewSeq else { return }
        let now = Date()
        if !isFinished,
           let lastSent = lastAutoMarkReadAtByScope[scope],
           now.timeIntervalSince(lastSent) < 1.5 {
            return
        }
        lastAutoMarkReadAtByScope[scope] = now
        markScopeReadImmediately(
            hostId: scope.hostId,
            agentId: scope.agentId,
            latestSeqHint: currentLatest,
            force: isFinished
        )
    }
}
