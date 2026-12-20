import Foundation

// MARK: - Session Selection, Stage Delta Sync & Atomic Cross-Host Navigation

extension OrbitIosStore {

    func seedDemoChatShowcase() {
        isDemoChatMode = true
        let demoHostId = "demo-host"
        let demoAgentId = "demo-agent-ios-parity"
        let demoCwd = "~/Code/orbit"
        let demoHost = FfiHostCard(
            hostId: demoHostId,
            displayName: "Devbox Studio",
            hostname: "devbox.local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 7474,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 14,
            daemonVersion: appShortVersion,
            daemonProtocolVersion: 1,
            clientProtocolVersion: 1,
            osArch: "aarch64-apple-darwin",
            daemonPubkeyB64: "demoPubKeyOrbit082",
            directEndpoints: ["ws://127.0.0.1:7474"],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode, .codex],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: false,
            meshParticipate: true
        )
        let demoCard = FfiAgentCard(
            agentId: demoAgentId,
            workspaceId: "demo-ws-1",
            cwd: demoCwd,
            title: "Align iOS Chat & Sidebar with Desktop v0.8.2",
            provider: .claudeCode,
            providerLabel: "Claude Code",
            model: "claude-sonnet-4-6",
            effort: .high,
            fastMode: false,
            mode: .acceptEdits,
            statusLabel: "Working",
            isRunning: true,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: false,
            hasPendingAsyncWork: false,
            isAwaitingPermission: false,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: "ios-parity",
            clusterSuggestion: nil,
            worktreeBranch: "feat/ios-parity",
            taskSummary: "Verifying markdown rendering & queue reorder",
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: nil,
            latestSeq: 22,
            createdAtRfc3339: nil,
            lastHumanPromptAtRfc3339: nil,
            updatedAtRfc3339: "2026-11-22T06:00:00Z",
            isPinned: true,
            seenSeq: 22,
            isUnread: false,
            queuedPrompts: [
                FfiQueuedPrompt(queueId: "demo-q1", displayText: "Run XCTest suite & capture iOS screenshots", badges: [], createdAtRfc3339: "2026-11-22T06:01:00Z")
            ],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: true,
            isBackgroundWaiting: false,
            supportsFastMode: false
        )
        let demoDetail = FfiHostDetail(
            revision: 1,
            host: demoHost,
            discoveredProjects: [],
            directoryListing: nil,
            providerCatalogs: cachedFallbackCatalogs,
            workspaces: [
                FfiWorkspaceSummary(
                    workspaceId: "demo-ws-1",
                    title: "Orbit iOS Parity",
                    cwd: demoCwd,
                    gitBranch: "feat/ios-parity",
                    isWorktree: true,
                    missionGoal: "Ship v0.8.2 parity across stage, composer, sidebar, and sheets.",
                    projectRoot: demoCwd,
                    sourceCwd: demoCwd,
                    boardRevision: 2,
                    isCurated: true,
                    updatedAtRfc3339: "2026-11-22T06:00:00Z"
                )
            ],
            agents: [demoCard],
            archivedAgents: [],
            lastCreatedAgentId: nil,
            replacedOptimisticAgents: [:],
            quotas: [],
            terminals: [],
            activeTerminalId: nil,
            activeTerminalSlot: 1,
            schedules: [],
            providerSubagents: [:],
            gitReposByCwd: [:],
            workspaceBoards: [:],
            workspaceEvents: [:],
            workspaceOrganizeStatus: [:],
            acpAgents: [],
            artifacts: [],
            conditionalTimers: [],
            goalRuns: [],
            monitorWatches: [],
            workflowRuns: []
        )
        hosts = [demoHost]
        hostDetailsByHostId[demoHostId] = demoDetail
        selectedHostId = demoHostId
        currentHostDetail = demoDetail
        selectedAgentId = demoAgentId
        activeCwd = demoCwd
        let counts1 = FfiTurnWorkCounts(
            editedFileCount: 2, createdFileCount: 1, commandCount: 1, readFileCount: 3, searchCount: 1,
            subagentCount: 1, mcpServerCount: 0, otherToolCount: 0, thoughtCount: 1, narrationCount: 1,
            actionSteps: 4, totalSteps: 5, failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0,
            additions: 48, deletions: 12
        )
        let summary1 = FfiWorkSummaryResult(counts: counts1, label: "5 steps · 2 edited", liveLabel: "Running", liveDetail: nil, labelIncludesFailure: false)
        let replyMd = """
        All **iOS v0.8.2** fixes are wired in [OrbitIosLogic.swift](Sources/Store/OrbitIosLogic.swift#L42):

        | Layer | Status | Verification |
        | --- | --- | --- |
        | Stage & Markdown | Aligned | Unit tested |
        | Sidebar & Modals | Aligned | Zero duplicate IDs |
        """
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let startMs = nowMs - 18_000
        let replyItem1 = FfiTimelineItem.assistantMessage(
            seq: 10, itemId: "demo-msg-1", text: replyMd, streaming: false,
            blocks: parseMarkdownPreview(markdown: replyMd, streaming: false), timestampMs: nowMs
        )
        let turn1 = FfiStageTurn(
            key: "demo-turn-1", turnIndex: 0, anchorSeq: 1,
            userPrompt: .userPrompt(seq: 1, messageId: "demo-u1", text: "Align iOS chat, markdown tables, and sidebar with Desktop v0.8.2", displayText: "Align iOS chat, markdown tables, and sidebar with Desktop v0.8.2", slashDirective: nil, badges: [], inferredBadges: [], blocks: [], timestampMs: startMs),
            agentMessage: nil, isCompactionCommand: false, foldedSteps: [],
            workCounts: counts1, workSummaryLabel: summary1.label, workSummaryLiveLabel: summary1.liveLabel,
            workSummaryLiveDetail: nil, workSummaryIncludesFailure: false,
            thoughtDurationMs: 2_400, workDurationMs: 6_800, turnDurationMs: 9_200,
            terminalReply: replyItem1, lastAssistantReply: replyItem1, notices: [], compactions: [],
            liveSegments: [
                .stepGroup(key: "demo-sg-1", firstSeq: 2, items: [
                    .assistantThinking(seq: 2, itemId: "demo-t1", text: "Auditing FFI bindings and iOS view lifecycles.", headline: "Auditing iOS vs Desktop parity", timestampMs: startMs + 2_000)
                ], summary: summary1, thoughtDurationMs: 2_400, workDurationMs: 6_800, startedAtMs: startMs, latestActivityMs: nowMs, hasFollowingContent: true, hasRunningStep: false, workOrdinal: 0, foldHint: nil),
                .assistantMessage(key: "demo-am-1", item: replyItem1)
            ],
            turnDiffs: [], hasError: false, hasUnrecoveredError: false, hasActiveItem: false,
            startedAtMs: startMs, completedAtMs: nowMs,
            latestActivityMs: nowMs, latestVisibleProgressMs: nowMs
        )
        agentStage = FfiAgentStage(
            revision: 1, hostId: demoHostId, agent: demoCard, turns: [turn1],
            pendingPermissions: [], pendingQuestions: [], sessionTurnDiffs: [],
            insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
            latestSeq: 22
        )
        agentStageHostId = demoHostId
        agentStageScopeKey = OrbitAgentLogic.stageScopeKey(hostId: demoHostId, agentId: demoAgentId)
    }

    public func selectAgent(_ agentId: String) {
        guard let hid = selectedHostId else { return }
        selectAgent(hostId: hid, agentId: agentId)
    }

    public func selectAgent(hostId: String, agentId: String) {
        #if DEBUG
        OrbitPerfProbe.shared.record(event: "select_agent_start", detail: [
            "host_id": hostId,
            "agent_id": agentId
        ])
        #endif
        if isShowingGlobalOverview { isShowingGlobalOverview = false }
        if isShowingPersonalAgentSetup { isShowingPersonalAgentSetup = false }
        didConsumeInitialSelection = true
        pendingRestoreAgentId = nil
        let wasDrawerOpen = isDrawerOpen
        let hostChanged = selectedHostId != hostId
        let agentChanged = selectedAgentId != agentId || hostChanged
        if agentChanged {
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
            if let prevScope = agentStageScopeKey, !prevScope.isEmpty {
                stageState.cacheCurrentSession(scopeKey: prevScope, stageTurnLimit: stageTurnLimit)
            }
            if inlineSubagentInspectorTarget != nil {
                inlineSubagentInspectorTarget = nil
                if padInspectorTab == .subagent {
                    padInspectorTab = .overview
                }
            }
        }
        sidePanelScopeStore.setActiveScope(hostId: hostId, agentId: agentId)
        if hostChanged {
            selectedHostId = hostId
            UserDefaults.standard.set(hostId, forKey: Self.lastSelectedHostIdDefaultsKey)
            currentHostDetail = hostDetailsByHostId[hostId]
            if gitReview != nil { gitReview = nil }
            if terminalScreen != nil { terminalScreen = nil }
            resetSelectedHostTransientProjections()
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
        }
        if agentChanged {
            postSwitchWorkTask?.cancel()
            postSwitchWorkTask = nil
            pendingTimelineRefreshWorkItem?.cancel()
            pendingTimelineRefreshWorkItem = nil
            pendingCoalescedStageForceFull = false
            stageHydrateTimeoutTask?.cancel()
            stageHydrateTimeoutTask = nil
            isStageFetchInFlight = false
            hasPendingStageFetch = false
            pendingFullStageFetch = false
            stageFetchEpoch &+= 1

            let targetScope = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: agentId)
            if let targetScope, let cachedLimit = stageState.restoreCachedSession(scopeKey: targetScope) {
                stageTurnLimit = cachedLimit
                agentStageScopeKey = targetScope
                if activeStageLoadError != nil { activeStageLoadError = nil }
                if isStageHydrating { isStageHydrating = false }
            } else {
                stageTurnLimit = 24
                stageHasOlderTurns = false
                agentStage = nil
                agentStageHostId = nil
                agentStageScopeKey = nil
                if activeStageLoadError != nil { activeStageLoadError = nil }
                if !isStageHydrating { isStageHydrating = true }
            }

            resetActiveSessionOccupancyState(clearInsights: hostChanged)
            if draftWorkspaceId != nil { draftWorkspaceId = nil }
            if draftWorktreeRepoPath != nil { draftWorktreeRepoPath = nil }
            if activeWorkspaceFilePath != nil { activeWorkspaceFilePath = nil }
            if activeWorkspaceFileLine != nil { activeWorkspaceFileLine = nil }
            if activeWorkspaceFileEndLine != nil { activeWorkspaceFileEndLine = nil }
        }
        if selectedAgentId != agentId {
            selectedAgentId = agentId
        }
        UserDefaults.standard.set(agentId, forKey: Self.lastSelectedAgentIdDefaultsKey)
        if wasDrawerOpen {
            lastCompactDrawerSwitchUptime = ProcessInfo.processInfo.systemUptime
            isDrawerOpen = false
        }

        let cardSnapshot = detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId }) ?? activeAgent
        let isPersonalAgent = cardSnapshot?.isPersonalRouter == true
        if !isPersonalAgent, let wsId = cardSnapshot?.workspaceId, !wsId.isEmpty {
            lastSelectedAgentByWorkspace["\(hostId)::\(wsId)"] = agentId
        }
        let fetchWorkspaceId = isPersonalAgent ? nil : cardSnapshot?.workspaceId
        let shouldFetchBoard: Bool = fetchWorkspaceId.flatMap { wsId in
            detail(forHostId: hostId)?.workspaces.first(where: { $0.workspaceId == wsId })
                .map { $0.isCurated || $0.boardRevision > 0 }
        } ?? false

        // Prioritize timeline catchup & stage delta read immediately so target rows render ASAP.
        if let core {
            coreWriteQueue.async {
                core.openAgentTimeline(hostId: hostId, agentId: agentId)
            }
        }
        reloadAgentStage(hostId: hostId, agentId: agentId)

        var deferredCwdRefresh: String? = nil
        if let card = cardSnapshot {
            batchModelSelectionUpdates {
                if selectedProvider != card.provider { selectedProvider = card.provider }
                if selectedModel != card.model { selectedModel = card.model }
                if selectedEffort != card.effort { selectedEffort = card.effort }
                if fastModeEnabled != card.fastMode { fastModeEnabled = card.fastMode }
                if selectedMode != card.mode { selectedMode = card.mode }
            }
            if !isPersonalAgent {
                if updateActiveWorkspaceCwd(card.cwd, deferNetworkRefresh: wasDrawerOpen) {
                    deferredCwdRefresh = card.cwd
                }
            }
        }
        if agentChanged {
            restoreComposerDraftForCurrentScope()
        }

        let selectionGen = stageSelectionGeneration
        let deferredCwd = deferredCwdRefresh
        let seenSeqSnapshot = cardSnapshot?.latestSeq ?? 0
        if wasDrawerOpen {
            // Defer non-critical RPC/SQLite/LiveActivity work until the ~280ms drawer close spring finishes.
            postSwitchWorkTask?.cancel()
            postSwitchWorkTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 280_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.postSwitchWorkTask = nil
                self.runSecondaryPostSwitchWork(
                    selectionGen: selectionGen,
                    hostId: hostId,
                    agentId: agentId,
                    fetchWorkspaceId: fetchWorkspaceId,
                    shouldFetchBoard: shouldFetchBoard,
                    deferredCwd: deferredCwd,
                    cardLatestSeq: seenSeqSnapshot,
                    agentChanged: agentChanged,
                    hostChanged: hostChanged,
                    isPersonalAgent: isPersonalAgent,
                    wasDrawerOpen: wasDrawerOpen
                )
            }
        } else {
            runSecondaryPostSwitchWork(
                selectionGen: selectionGen,
                hostId: hostId,
                agentId: agentId,
                fetchWorkspaceId: fetchWorkspaceId,
                shouldFetchBoard: shouldFetchBoard,
                deferredCwd: deferredCwd,
                cardLatestSeq: seenSeqSnapshot,
                agentChanged: agentChanged,
                hostChanged: hostChanged,
                isPersonalAgent: isPersonalAgent,
                wasDrawerOpen: wasDrawerOpen
            )
        }
        maybeOpenPendingLaunchPadDiff()
        hapticLight()
    }

    func runSecondaryPostSwitchWork(
        selectionGen: UInt64,
        hostId: String,
        agentId: String,
        fetchWorkspaceId: String?,
        shouldFetchBoard: Bool,
        deferredCwd: String?,
        cardLatestSeq: UInt64,
        agentChanged: Bool,
        hostChanged: Bool,
        isPersonalAgent: Bool,
        wasDrawerOpen: Bool
    ) {
        guard stageSelectionGeneration == selectionGen,
              selectedHostId == hostId,
              selectedAgentId == agentId else {
            return
        }
        if let core {
            coreWriteQueue.async {
                core.listProviderSubagents(hostId: hostId, parentAgentId: agentId)
                if let wsId = fetchWorkspaceId, !wsId.isEmpty {
                    core.fetchWorkspaceEvents(hostId: hostId, workspaceId: wsId, limit: 40)
                    if shouldFetchBoard {
                        core.fetchWorkspaceBoard(hostId: hostId, workspaceId: wsId)
                    }
                }
            }
        }
        if let cwd = deferredCwd {
            dispatchWorkspaceCwdRefresh(hostId: hostId, cwd: cwd)
        }
        let seenSeq = max(cardLatestSeq, agentStage?.latestSeq ?? 0)
        markAgentSeen(
            hostId: hostId,
            agentId: agentId,
            seq: seenSeq,
            force: true,
            refreshSidebarAfter: false
        )
        markAgentReadOnCore(hostId: hostId, agentId: agentId)
        if agentChanged {
            hydrateRemoteSyncedComposerDraft(hostId: hostId, agentId: agentId)
            if hostChanged {
                refreshUsageInsights()
            }
        }
        if !isPersonalAgent {
            refreshContextOccupancy(force: true)
            syncContextOccupancyPolling()
        } else {
            resetActiveSessionOccupancyState(clearInsights: false)
        }
        refreshSidebar()
        refreshGlobalPendingDecisions()
        refreshPersonalAgentBriefingState()
        if wasDrawerOpen {
            syncLiveActivityFromFleetState(stageAgent: stageState.agentStage?.agent)
        }
    }

    func refreshStageProjection(using agent: FfiAgentCard? = nil) {
        let card = agent ?? activeAgent
        let running = card?.isForegroundRunning == true && !(agentStage?.turns.isEmpty ?? true)
        let hasLiveBg = agentStage?.insights.backgroundTasks.contains(where: { $0.status == .running }) ?? false
        stageState.updateCachedFlattenedRows(
            isLatestTurnActive: running,
            activeTurnKey: stageState.activeTurnKey,
            agentStatusLabel: running ? card?.statusLabel : nil,
            hasLiveBackgroundTasks: running && hasLiveBg,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: selectedAgentId != nil && card?.isPersonalRouter == true
        )
    }

    func scheduleStageReloadAfterPrepend(hostId: String, agentId: String) {
        scheduleCoalescedStageReload(hostId: hostId, agentId: agentId)
    }

    func scheduleCoalescedStageReload(hostId: String, agentId: String, forceFull: Bool = false) {
        if isStageFetchInFlight {
            hasPendingStageFetch = true
            pendingFullStageFetch = pendingFullStageFetch || forceFull
            return
        }
        pendingCoalescedStageForceFull = pendingCoalescedStageForceFull || forceFull
        guard pendingTimelineRefreshWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingTimelineRefreshWorkItem = nil
                let shouldForceFull = self.pendingCoalescedStageForceFull
                self.pendingCoalescedStageForceFull = false
                self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: shouldForceFull)
            }
        }
        pendingTimelineRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }

    public func loadOlderStageTurns() {
        Task { [weak self] in
            _ = await self?.loadOlderStagePrependParity(localPageSize: 20, remoteEventStep: 200)
        }
    }

    /// Recovery when core cannot describe the head splice. Keep the existing window size
    /// as the minimum for the next full read, with room for the requested older page.
    func reloadExpandedStageWindow(hostId: String, agentId: String, additionalTurns: UInt32) {
        let loaded = UInt32(clamping: agentStage?.turns.count ?? 0)
        stageTurnLimit = max(stageTurnLimit, loaded + min(additionalTurns, UInt32.max - loaded))
        reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: true)
    }

    public func reloadAgentStage(hostId: String, agentId: String) {
        reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: false)
    }

    func reloadAgentStage(hostId: String, agentId: String, forceFull: Bool) {
        guard hostId == selectedHostId, agentId == selectedAgentId,
              !(isDemoChatMode && hostId == "demo-host") else {
            stageState.completeFallbackOlderTurnsLoading()
            return
        }
        guard let core else {
            isStageHydrating = false
            stageState.completeFallbackOlderTurnsLoading()
            return
        }
        if isStageFetchInFlight {
            hasPendingStageFetch = true
            pendingFullStageFetch = pendingFullStageFetch || forceFull
            return
        }

        let targetScope = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: agentId)
        let sameStage = agentStageScopeKey == targetScope && agentStageHostId == hostId
        let requestedSinceRev = sameStage ? agentStage?.revision : nil
        let requestedWindowStart = sameStage ? stageState.windowStartTurnIndex : nil
        let requestedAuxRev = sameStage ? stageState.auxRevision : nil
        let requestedPrependVersion = stageState.prependCommitVersion
        // An empty hydration response has no loaded window to preserve, even with a revision.
        let isInitialTail = !sameStage || (isStageHydrating && agentStage?.turns.isEmpty == true)
        let needsReset = forceFull || isInitialTail
        let limit = max(stageTurnLimit, sameStage ? UInt32(clamping: agentStage?.turns.count ?? 0) : 0)
        let epoch = stageFetchEpoch
        let hostEpoch = hostSelectionEpoch
        let agentEpoch = stageSelectionGeneration
        let request = FfiAgentStageDeltaRequest(
            hostId: hostId, agentId: agentId,
            sinceRevision: needsReset ? 0 : requestedSinceRev ?? 0,
            sinceAuxRevision: needsReset ? nil : requestedAuxRev,
            turnLimit: !isInitialTail && (requestedSinceRev ?? 0) > 0 && requestedWindowStart == 0 ? nil : limit,
            sinceWindowStartTurnIndex: needsReset ? nil : requestedWindowStart
        )
        isStageFetchInFlight = true

        stageReadQueue.async { [weak self] in
            let delta = core.agentStageDeltaRequest(req: request)
            Task { @MainActor [weak self] in
                guard let self, self.stageFetchEpoch == epoch else { return }
                self.isStageFetchInFlight = false
                let followUp = self.hasPendingStageFetch
                let followUpFull = self.pendingFullStageFetch
                self.hasPendingStageFetch = false
                self.pendingFullStageFetch = false
                guard self.core === core, self.hostSelectionEpoch == hostEpoch,
                      self.stageSelectionGeneration == agentEpoch,
                      self.selectedHostId == hostId, self.selectedAgentId == agentId else {
                    if let host = self.selectedHostId, let agent = self.selectedAgentId {
                        self.reloadAgentStage(hostId: host, agentId: agent)
                    }
                    return
                }
                let currentSameStage = self.agentStageScopeKey == targetScope && self.agentStageHostId == hostId
                guard (currentSameStage ? self.agentStage?.revision : nil) == requestedSinceRev,
                      (currentSameStage ? self.stageState.windowStartTurnIndex : nil) == requestedWindowStart,
                      (currentSameStage ? self.stageState.auxRevision : nil) == requestedAuxRev,
                      self.stageState.prependCommitVersion == requestedPrependVersion else {
                    self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: forceFull || followUpFull)
                    return
                }
                guard delta.hostId == hostId, delta.agent.map({ $0.agentId == agentId }) ?? true else { return }
                if request.sinceRevision > 0 && !delta.reset &&
                    (Int(delta.replaceFromTurnIndex) > (self.agentStage?.turns.count ?? 0)
                     || delta.windowStartTurnIndex != requestedWindowStart) {
                    self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: true)
                    return
                }
                if !isInitialTail, let requestedWindowStart, delta.windowStartTurnIndex > requestedWindowStart,
                   requestedWindowStart < delta.totalTurnCount {
                    let minimumLimit = delta.totalTurnCount - requestedWindowStart
                    self.stageTurnLimit = max(self.stageTurnLimit, minimumLimit)
                    self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: true)
                    return
                }
                // A remote page may invalidate the regular tail cursor. Let the pagination
                // owner apply that head splice so it can also preserve the scroll anchor.
                if self.stageState.isLoadingOlderTurns, !forceFull, requestedSinceRev != nil,
                   delta.replaceFromTurnIndex == 0, let first = delta.changedTurns.first,
                   let currentFirst = self.agentStage?.turns.first, first.key != currentFirst.key {
                    self.stageState.signalOlderHistory(hostId: hostId, agentId: agentId)
                    return
                }
                self.applyStageDeltaOnMain(
                    hostId: hostId, agentId: agentId, targetScope: targetScope,
                    delta: delta, epoch: epoch, fullRead: request.sinceRevision == 0
                )
                if request.sinceRevision == 0 || delta.reset {
                    self.stageState.completeFallbackOlderTurnsLoading()
                }
                if followUp {
                    self.scheduleCoalescedStageReload(hostId: hostId, agentId: agentId, forceFull: followUpFull)
                }
            }
        }
    }

    func applyStageDeltaOnMain(
        hostId: String,
        agentId: String,
        targetScope: String?,
        delta: FfiAgentStageDelta,
        epoch: UInt64,
        fullRead: Bool
    ) {
        let currentSameStage = targetScope != nil
            && self.agentStageScopeKey == targetScope
            && self.agentStage?.hostId == hostId
            && self.agentStageHostId == hostId
            && self.agentStage?.agent?.agentId == agentId
        let existingTurnsCount = self.agentStage?.turns.count ?? 0

        let canIncremental = !fullRead && !delta.reset
            && currentSameStage
            && self.agentStage != nil
            && Int(delta.replaceFromTurnIndex) <= existingTurnsCount
        let stage = buildStageFromDelta(
            delta,
            current: self.agentStage,
            canIncremental: canIncremental
        )

        let reuseAux = canIncremental && delta.auxUnchanged && delta.auxRevision == stageState.auxRevision
        let projectionAgent: FfiAgentCard? = {
            if let sa = stage.agent, let aa = activeAgent {
                return OrbitStageDisclosureScrollLogic.shouldPreferStageCard(
                    stageLatestSeq: sa.latestSeq,
                    detailLatestSeq: aa.latestSeq
                ) ? sa : aa
            }
            return stage.agent ?? activeAgent
        }()
        let changedMetadata = stageState.auxRevision != delta.auxRevision
        let projectionRunning = projectionAgent?.isForegroundRunning == true && !stage.turns.isEmpty
        let hasLiveBg = stage.insights.backgroundTasks.contains(where: { $0.status == .running })
        // Coalesce `setAgentStage` + projection options + pagination metadata atomically.
        stageState.performBatchedMutation {
            stageState.applyAgentStageAndProjection(
                stage,
                force: !reuseAux && changedMetadata,
                replaceFromTurnIndex: canIncremental ? Int(delta.replaceFromTurnIndex) : nil,
                isLatestTurnActive: projectionRunning,
                activeTurnKey: delta.activeTurnKey,
                agentStatusLabel: projectionRunning ? projectionAgent?.statusLabel : nil,
                hasLiveBackgroundTasks: projectionRunning && hasLiveBg,
                stepDisplayMode: stepDisplayMode,
                isPersonalAgentSession: selectedAgentId != nil && projectionAgent?.isPersonalRouter == true
            )
            if stageState.auxRevision != delta.auxRevision {
                stageState.auxRevision = delta.auxRevision
            }
            if stageState.windowStartTurnIndex != delta.windowStartTurnIndex {
                stageState.windowStartTurnIndex = delta.windowStartTurnIndex
            }
            let derivedOldestSeq: UInt64 = stage.turns.first.map { turn in
                let earliest = OrbitStageStreamState.earliestSeq(in: turn)
                return earliest > 0 ? earliest : turn.anchorSeq
            } ?? 0
            let nextOldestSeq: UInt64 = (delta.windowStartTurnIndex > 0 || delta.oldestLoadedSeq == 0)
                ? derivedOldestSeq
                : delta.oldestLoadedSeq
            if stageState.oldestLoadedSeq != nextOldestSeq {
                stageState.oldestLoadedSeq = nextOldestSeq
            }
            if stageState.totalTurnCount != delta.totalTurnCount {
                stageState.totalTurnCount = delta.totalTurnCount
            }
            if stageState.activeTurnKey != delta.activeTurnKey {
                stageState.activeTurnKey = delta.activeTurnKey
            }
            if !reuseAux && stageState.pendingPlanApproval != delta.pendingPlanApproval {
                stageState.pendingPlanApproval = delta.pendingPlanApproval
            }
            stageState.setStageHasOlderTurns(delta.hasOlderTurns || delta.hasOlderHistory)
            stageState.setHasOlderHistory(delta.hasOlderHistory)
            self.agentStageHostId = hostId
        }
        self.agentStageScopeKey = targetScope
        self.reconcileDraftAgainstObservedStagePrompts(
            hostId: hostId,
            agentId: agentId,
            stage: stage,
            agentCard: projectionAgent
        )

        let expectedNonEmpty = (stage.agent?.latestSeq ?? 0) > 0 || stage.latestSeq > 0
        let stillCatchingUp = stage.turns.isEmpty && expectedNonEmpty && (stage.revision == 0 || !self.isNetworkOffline)
        if stillCatchingUp {
            self.isStageHydrating = true
            if self.stageHydrateTimeoutTask == nil {
                self.stageHydrateTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard let self,
                          self.stageFetchEpoch == epoch,
                          self.selectedHostId == hostId,
                          self.selectedAgentId == agentId else {
                        return
                    }
                    self.stageHydrateTimeoutTask = nil
                    self.isStageHydrating = false
                }
            }
        } else {
            self.stageHydrateTimeoutTask?.cancel()
            self.stageHydrateTimeoutTask = nil
            self.isStageHydrating = false
        }
        self.activeStageLoadError = nil
        let appliedFingerprint = "\(hostId)::\(agentId)::\(stage.revision)::\(delta.auxRevision)::\(stage.latestSeq)::\(stage.turns.count)::\(stage.turns.first?.key ?? "")::\(stage.turns.last?.key ?? "")::\(self.isStageHydrating)"
        let isDuplicateAppliedStage = (self.lastAppliedStageFingerprint == appliedFingerprint)
        self.lastAppliedStageFingerprint = appliedFingerprint
        #if DEBUG
        if !isDuplicateAppliedStage {
            OrbitPerfProbe.shared.record(event: "stage_turns_applied", detail: [
                "host_id": hostId,
                "agent_id": agentId,
                "turns_count": stage.turns.count,
                "latest_seq": Int(stage.latestSeq),
                "hydrating": self.isStageHydrating
            ])
        }
        #endif
        if isDuplicateAppliedStage && currentSameStage && !changedMetadata {
            return
        }
        if let card = stage.agent {
            applyAuthoritativeAgentConfig(card)
            if !card.isPersonalRouter && !card.cwd.isEmpty && card.cwd != self.activeCwd {
                self.updateActiveWorkspaceCwd(card.cwd)
            }
            if hostId == self.selectedHostId && agentId == self.selectedAgentId && !self.isDraftNewSession {
                self.markAgentSeen(
                    hostId: hostId,
                    agentId: agentId,
                    seq: max(card.latestSeq, stage.latestSeq),
                    force: card.isUnread,
                    refreshSidebarAfter: !card.isForegroundRunning
                )
            }
        } else if hostId == self.selectedHostId && agentId == self.selectedAgentId && !self.isDraftNewSession {
            self.markAgentSeen(hostId: hostId, agentId: agentId, seq: stage.latestSeq, refreshSidebarAfter: false)
        }

        if hostId == self.selectedHostId && agentId == self.selectedAgentId {
            let awaitingDecision = !stage.pendingPermissions.isEmpty
                || !stage.pendingQuestions.isEmpty
                || (stage.agent?.isAwaitingPermission ?? false)
            let isBusy = self.isActiveAgentTurnBusy || awaitingDecision
            self.evaluateAgentQueueDrain(hostId: hostId, agentId: agentId, isBusy: isBusy)
            self.observeActiveAgentOccupancySignals()
        }
        updateActivePendingDecisions()
        let isWithinDrawerSettleWindow = (ProcessInfo.processInfo.systemUptime - lastCompactDrawerSwitchUptime) < 0.28
        if !isWithinDrawerSettleWindow {
            syncLiveActivityFromFleetState(stageAgent: stage.agent)
        }
    }

    func switchSelectedHostAtomicallyForNavigation(
        _ hostId: String,
        targetCwd: String? = nil,
        restoreDraft: Bool = true
    ) {
        let clean = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != selectedHostId else { return }
        didConsumeInitialSelection = true
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        isDrawerOpen = false
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
        postSwitchWorkTask?.cancel()
        postSwitchWorkTask = nil
        if let prevScope = agentStageScopeKey, !prevScope.isEmpty {
            stageState.cacheCurrentSession(scopeKey: prevScope, stageTurnLimit: stageTurnLimit)
        }
        selectedAgentId = nil
        pendingRestoreAgentId = nil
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
        activeExtraDirs = []
        draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
        draftWorkspaceId = nil
        draftWorktreeRepoPath = nil
        activeComposerScopeKey = ""
        selectedHostId = clean
        UserDefaults.standard.set(clean, forKey: Self.lastSelectedHostIdDefaultsKey)
        currentHostDetail = hostDetailsByHostId[clean]
        gitReview = nil
        terminalScreen = nil
        resetSelectedHostTransientProjections()
        if let hostDefault = hostDefaultComposerSelections[clean] {
            selectedProvider = hostDefault.provider
            selectedModel = hostDefault.modelId
            selectedEffort = hostDefault.effort
            hasSyncedLiveCatalogDefault = hostDefault.modelId != nil
        } else if let saved = draftSelectionsByHostProvider[draftModelKey(hostId: clean, for: selectedProvider)] {
            selectedModel = saved.modelId
            selectedEffort = saved.effort
            hasSyncedLiveCatalogDefault = true
        } else {
            hasSyncedLiveCatalogDefault = false
            selectedModel = nil
            selectedEffort = nil
        }
        if let targetCwd, !targetCwd.isEmpty {
            activeCwd = targetCwd
        } else {
            let fallbackCwd = defaultDraftCwd(forHostId: clean)
            activeCwd = fallbackCwd.isEmpty ? "~" : fallbackCwd
        }
        if restoreDraft {
            restoreComposerDraftForCurrentScope()
            hydrateRemoteSyncedComposerDraft(hostId: clean, agentId: nil)
        }
        let shouldConnect = OrbitFormatters.shouldConnectHostOnRefresh(connectionState(forHostId: clean))
        if let core {
            coreWriteQueue.async {
                if shouldConnect {
                    core.connectHost(hostId: clean)
                }
                core.refreshHost(hostId: clean)
                core.refreshProviderModels(hostId: clean, forceRefresh: false)
                core.refreshQuotas(hostId: clean)
            }
        }
        reloadHostDetail(clean)
        refreshUsageInsights()
        if restoreDraft {
            refreshSidebar()
            refreshGlobalPendingDecisions()
        }
        scheduleRefreshResolvedModelSelection()
    }
}
