import Foundation
import SwiftUI

// MARK: - Computed Helpers, Sidebar Projections & Model Selection

extension OrbitIosStore {

    /// Returns the host detail for the currently selected host, never returning a stale detail from another host.
    var selectedHostDetail: FfiHostDetail? {
        guard let hid = selectedHostId, !hid.isEmpty else { return nil }
        if let current = currentHostDetail, current.host.hostId == hid {
            return current
        }
        return hostDetailsByHostId[hid]
    }

    public var activeHost: FfiHostCard? {
        guard let hid = selectedHostId, !hid.isEmpty else {
            return nil
        }
        if let found = hosts.first(where: { $0.hostId == hid }) {
            return found
        }
        if let detailHost = selectedHostDetail?.host, detailHost.hostId == hid {
            return detailHost
        }
        return nil
    }

    public var activeAgent: FfiAgentCard? {
        guard let aid = selectedAgentId else { return nil }
        let stageCard: FfiAgentCard? = {
            guard let sa = agentStage?.agent,
                  sa.agentId == aid,
                  (agentStageHostId == nil || agentStageHostId == selectedHostId) else { return nil }
            return sa
        }()
        let detailCard: FfiAgentCard? = {
            if let selectedHostId,
               let matched = hostDetailsByHostId[selectedHostId]?.agents.first(where: { $0.agentId == aid }) {
                return matched
            }
            if let matched = selectedHostDetail?.agents.first(where: { $0.agentId == aid }) {
                return matched
            }
            return nil
        }()
        // Prefer whichever card carries a strictly newer `latestSeq`; on ties prefer `detailCard`
        // so `HostChanged` transitions (`Running -> Idle / waiting`) reflect immediately.
        if let stageCard, let detailCard {
            return OrbitStageDisclosureScrollLogic.shouldPreferStageCard(
                stageLatestSeq: stageCard.latestSeq,
                detailLatestSeq: detailCard.latestSeq
            ) ? stageCard : detailCard
        }
        return detailCard ?? stageCard
    }

    public var isDraftNewSession: Bool {
        selectedAgentId == nil
    }

    /// Single source of truth for foreground execution (matching Desktop `isAgentForegroundRunning`).
    /// Background-only waiting states and pending approval waits never mark a finished turn spinning or show red Stop.
    public var isActiveAgentRunning: Bool {
        activeAgent?.isForegroundRunning == true
    }

    /// True while a pending tool permission or clarifying question is blocking completion.
    public var isActiveAgentAwaitingDecision: Bool {
        if !demoPendingPermissions.isEmpty || !demoPendingQuestions.isEmpty {
            return true
        }
        if activeAgent?.isAwaitingPermission == true {
            return true
        }
        if let stage = agentStage,
           stage.hostId == selectedHostId,
           (stage.agent == nil || stage.agent?.agentId == selectedAgentId),
           (!stage.pendingPermissions.isEmpty
            || !stage.pendingQuestions.isEmpty
            || stage.pendingPlanApproval != nil
            || stageState.pendingPlanApproval != nil) {
            return true
        }
        return false
    }

    /// True while an active foreground turn or autonomous wakeup is executing, OR while a pending
    /// tool permission / clarifying question is blocking completion (so follow-ups enqueue safely).
    public var isActiveAgentTurnBusy: Bool {
        isActiveAgentRunning || isActiveAgentAwaitingDecision
    }

    /// True when the currently active session is the host's canonical Personal Agent.
    public var isActiveAgentPersonalAgent: Bool {
        guard !isDraftNewSession, let agent = activeAgent else { return false }
        return agent.isPersonalRouter
    }

    /// True when no foreground turn is active, yet the agent still has running background tasks.
    public var isActiveAgentBackgroundWaiting: Bool {
        guard let agent = activeAgent else { return false }
        if let state = agent.activityState {
            return state == .waitingForBackgroundTask || state == .waitingForTimer
        }
        if agent.isBackgroundWaiting { return true }
        let hasBgTasks = agent.hasBackgroundTasks || !(agentStage?.insights.backgroundTasks.isEmpty ?? true)
        return hasBgTasks && !agent.isForegroundRunning
    }

    var activePlanSessionKey: String? {
        guard let hostId = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hostId.isEmpty,
              let agentId = selectedAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentId.isEmpty else {
            return nil
        }
        return "\(hostId)::\(agentId)"
    }

    public func activePlanShelfEvaluation() -> OrbitPlanShelfEvaluation {
        let steps = stageState.agentStage?.insights.planSteps ?? []
        let inputs: [OrbitPlanShelfStepInput] = steps.map { step in
            let mappedStatus: OrbitPlanShelfStepStatus
            switch step.status {
            case .completed:
                mappedStatus = .completed
            case .inProgress:
                mappedStatus = .inProgress
            case .skipped:
                mappedStatus = .skipped
            case .failed:
                mappedStatus = .failed
            case .pending:
                mappedStatus = .pending
            }
            return OrbitPlanShelfStepInput(id: step.id, status: mappedStatus, updatedSeq: step.updatedSeq)
        }
        let latestAnchorSeq = stageState.agentStage?.turns.last?.anchorSeq
        let sessionKey = activePlanSessionKey
        let dismissedKey = sessionKey.flatMap { dismissedPlanVersionBySession[$0] }
        let observedLive = sessionKey.map { observedLivePlanSessions.contains($0) } ?? false
        return OrbitPlanShelfLogic.evaluate(
            steps: inputs,
            latestTurnAnchorSeq: latestAnchorSeq,
            isTurnBusy: isActiveAgentTurnBusy,
            dismissedVersionKey: dismissedKey,
            observedLiveInSession: observedLive
        )
    }

    public func markActivePlanObservedLiveIfNeeded() {
        guard let sessionKey = activePlanSessionKey else { return }
        let eval = activePlanShelfEvaluation()
        guard eval.total > 0 else { return }
        if isActiveAgentTurnBusy && !eval.isFromPreviousTurn {
            observedLivePlanSessions.insert(sessionKey)
        }
    }

    public func dismissActivePlanShelf() {
        guard let sessionKey = activePlanSessionKey else { return }
        let eval = activePlanShelfEvaluation()
        guard !eval.versionKey.isEmpty else { return }
        dismissedPlanVersionBySession[sessionKey] = eval.versionKey
    }

    public func detail(forHostId hostId: String?) -> FfiHostDetail? {
        guard let hostId, !hostId.isEmpty else { return selectedHostDetail }
        if let cached = hostDetailsByHostId[hostId] {
            return cached
        }
        if currentHostDetail?.host.hostId == hostId {
            return currentHostDetail
        }
        return nil
    }

    static func canonicalizeSymlinkPath(_ path: String) -> String {
        let norm = OrbitPathLogic.normalizePath(path)
        if norm.hasPrefix("/private/var/") {
            return "/var/" + norm.dropFirst("/private/var/".count)
        }
        if norm == "/private/var" { return "/var" }
        if norm.hasPrefix("/private/tmp/") {
            return "/tmp/" + norm.dropFirst("/private/tmp/".count)
        }
        if norm == "/private/tmp" { return "/tmp" }
        return norm
    }

    public func isActiveFolderGitRepo(hostId: String? = nil, cwd: String? = nil) -> Bool {
        let hid = hostId ?? selectedHostId ?? ""
        let rawTarget = OrbitPathLogic.normalizePath(cwd ?? activeCwd)
        let canonTarget = Self.canonicalizeSymlinkPath(rawTarget)
        if let cached = isGitRepoCache["\(hid)::\(rawTarget)"] ?? isGitRepoCache["\(hid)::\(canonTarget)"] {
            return cached
        }
        if let detail = detail(forHostId: hid),
           let inspected = detail.gitReposByCwd.first(where: {
               OrbitPathLogic.areCanonicalPathsEqual($0.key, rawTarget)
                   || Self.canonicalizeSymlinkPath($0.key) == canonTarget
           })?.value {
            return inspected.isGitRepo || !inspected.nestedGitRepos.isEmpty
        }
        if let review = gitReview, review.hostId == hid,
           (OrbitPathLogic.areCanonicalPathsEqual(review.cwd, rawTarget)
            || Self.canonicalizeSymlinkPath(review.cwd) == canonTarget) {
            return review.isGitRepo
        }
        if let repo = detail(forHostId: hid)?.discoveredProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, rawTarget)
                || Self.canonicalizeSymlinkPath($0.path) == canonTarget
        }) {
            return (repo.gitBranch?.isEmpty == false)
        }
        return false
    }

    public var isActiveCwdGitRepo: Bool {
        isActiveFolderGitRepo(hostId: selectedHostId, cwd: activeCwd)
    }

    public func overviewBadgeTone(forAgent agent: FfiAgentCard, hostId: String) -> OrbitBadgeTone {
        let subagentApproval = pendingSubagentApprovalCount(forParentHostId: hostId, parentAgentId: agent.agentId) > 0
        let isError = agent.statusLabel.lowercased().contains("error") || agent.statusLabel.lowercased().contains("fail")
        return OrbitAgentLogic.overviewBadgeTone(
            hasPendingApproval: agent.isAwaitingPermission,
            hasSubagentApproval: subagentApproval,
            isError: isError,
            hasUnread: isThreadUnread(hostId: hostId, agent: agent),
            hasBackgroundTasks: agent.hasBackgroundTasks,
            isRunning: agent.isForegroundRunning
        )
    }

    public func topBarOverviewBadgeTone(
        forAgent agent: FfiAgentCard,
        hostId: String,
        isOverviewVisible: Bool
    ) -> OrbitBadgeTone {
        if agent.isPersonalRouter {
            let needsYou = Int(personalAgentBriefing?.counts.needsYou ?? totalPendingApprovals)
            let running = Int(personalAgentBriefing?.counts.running ?? 0)
            return OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: isOverviewVisible,
                isPersonalAgent: true,
                briefingNeedsYouCount: needsYou,
                briefingRunningCount: running,
                hasPendingApproval: agent.isAwaitingPermission
            )
        }
        let detail = detail(forHostId: hostId)
        let subagentApproval = pendingSubagentApprovalCount(forParentHostId: hostId, parentAgentId: agent.agentId) > 0
        let isError = agent.statusLabel == "Error" || agent.attentionLabel == "error"
        let hasRunningManagedSubagents = detail?.agents.contains(where: { child in
            let sameHost = (child.parentHostId ?? hostId) == hostId
            return sameHost && child.parentAgentId == agent.agentId && child.archivedAtRfc3339 == nil
                && (child.isForegroundRunning || child.isAsyncWorkRunning)
        }) ?? false
        let hasRunningProviderSubagents = (detail?.providerSubagents[agent.agentId] ?? [])
            .contains(where: { $0.status == .running })
        let hasRunningSubagents = agent.hasRunningSubagents || hasRunningManagedSubagents || hasRunningProviderSubagents
        let hasActiveGoal = (detail?.goalRuns ?? []).contains(where: {
            $0.agentId == agent.agentId && OrbitIosGoalShelfModel.isActiveOrPaused($0.status)
        })
        let hasArmedTimers = agent.hasArmedTimers || (detail?.conditionalTimers ?? []).contains(where: {
            $0.agentId == agent.agentId && $0.state == .armed
        })
        return OrbitAgentLogic.topBarOverviewBadgeTone(
            isOverviewVisible: isOverviewVisible,
            isPersonalAgent: false,
            hasPendingApproval: agent.isAwaitingPermission,
            hasSubagentApproval: subagentApproval,
            isError: isError,
            hasRunningSubagents: hasRunningSubagents,
            hasBackgroundTasks: agent.hasBackgroundTasks,
            hasActiveGoal: hasActiveGoal,
            hasArmedTimers: hasArmedTimers
        )
    }

    public func pendingSubagentApprovalCount(forParentHostId hostId: String, parentAgentId: String) -> Int {
        guard let detail = detail(forHostId: hostId) else { return 0 }
        return detail.agents.filter { child in
            let sameHost = (child.parentHostId ?? hostId) == hostId
            return sameHost && child.parentAgentId == parentAgentId && child.isAwaitingPermission && child.archivedAtRfc3339 == nil
        }.count
    }

    public var canShowInlineDiffInspector: Bool {
        guard resolvedViewportLayout.supportsInlineInspector else {
            return false
        }
        if resolvedViewportLayout.layoutClass == .duoBook {
            return true
        }
        if containerWidth >= 1024 {
            return true
        }
        let sidebarOccupied: CGFloat = isPadSidebarCollapsed ? 0 : CGFloat(resolvedViewportLayout.preferredSidebarWidth)
        return (containerWidth - sidebarOccupied) >= 620
    }

    public var hasDemoStageOverlay: Bool {
        !demoPendingPermissions.isEmpty || !demoPendingQuestions.isEmpty || hasDemoComposerLaunch
    }

    public var activeAgentQueueKey: String? {
        guard let hid = selectedHostId, let aid = selectedAgentId else { return nil }
        return "\(hid)::\(aid)"
    }

    public var activeQueuedPrompts: [QueuedPromptItem] {
        guard let key = activeAgentQueueKey, let aid = selectedAgentId else { return [] }
        let localList = queuedPromptsByAgent[key] ?? []
        if selectedHostDetail?.host.supportsServerQueue == true {
            // Prefer the freshly refreshed `selectedHostDetail` card over `agentStage?.agent`
            // because queue mutations emit `HostChanged` without necessarily emitting `TimelineChanged`.
            let freshCard = selectedHostDetail?.agents.first(where: { $0.agentId == aid }) ?? activeAgent
            let serverList = freshCard?.queuedPrompts ?? []
            return serverList.map { q in
                if let cached = localList.first(where: { $0.id == q.queueId }) {
                    return cached
                }
                return QueuedPromptItem(
                    id: q.queueId,
                    text: q.displayText,
                    slashDirective: nil,
                    attachedContexts: [],
                    quotedDiffSnippets: [],
                    badges: q.badges
                )
            }
        }
        return localList
    }

    public var activeGitBranch: String? {
        if let review = activeScopedGitReview,
           let branch = review.branch, !branch.isEmpty {
            return branch
        }
        if let repo = selectedHostDetail?.discoveredProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, activeCwd)
        }), let branch = repo.gitBranch, !branch.isEmpty {
            return branch
        }
        if let ws = selectedHostDetail?.workspaces.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.cwd, activeCwd)
        }), let branch = ws.gitBranch, !branch.isEmpty {
            return branch
        }
        return nil
    }

    public var hostPinnedProjects: [FfiClientProject] {
        guard let hid = selectedHostId else { return [] }
        return projects.filter { $0.hostId == hid }
    }

    public var launchpadProjects: [FfiLaunchpadProject] {
        guard let hid = selectedHostId else { return [] }
        return (sidebarView?.launchpadProjects ?? []).filter { $0.hostId == hid }
    }

    public func refreshSidebar() {
        sidebarRefreshDirty = true
        scheduleSidebarProjection()
    }

    func scheduleSidebarProjection() {
        sidebarProjectionGeneration &+= 1
        guard sidebarProjectionTask == nil, sidebarSearchTask == nil, !sidebarProjectionInFlight,
              !sidebarRefreshInFlight, sidebarUpstreamReads == 0 else { return }
        sidebarProjectionTask = Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            self.sidebarProjectionTask = nil
            guard self.sidebarUpstreamReads == 0, self.sidebarSearchTask == nil else { return }
            if self.sidebarRefreshDirty {
                self.pullSidebar()
            } else {
                self.projectSidebarRows()
            }
        }
    }

    func finishSidebarUpstreamRead() {
        sidebarUpstreamReads -= 1
        scheduleSidebarProjection()
    }

    func currentUnsentDraftAgentKeys() -> Set<String> {
        var keys = Set<String>()
        for (scopeKey, draft) in composerDraftsByScope {
            guard scopeKey.hasPrefix("agent::"),
                  !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            keys.insert(String(scopeKey.dropFirst("agent::".count)))
        }
        return keys
    }

    func projectSidebarRows() {
        sidebarProjectionInFlight = true
        let generation = sidebarProjectionGeneration
        let builder = OrbitSidebarProjectionBuilder(
            expandedMoreProjectIds: expandedMoreProjectIds,
            collapsedProjectIds: collapsedProjectIds,
            expandedWorkspaceIds: expandedWorkspaceIds,
            collapsedWorkspaceIds: collapsedWorkspaceIds,
            collapsedInboxProjectIds: collapsedInboxProjectIds,
            draftAgentKeys: currentUnsentDraftAgentKeys(),
            threadManualOrder: threadManualOrder,
            useManualOrder: sidebarProjectSort == .manual
        )
        let sidebar = sidebarView
        let hosts = hosts
        let details = hostDetailsByHostId
        let hostId = selectedHostId
        let agentId = selectedAgentId
        let query = sidebarAppliedQuery
        let isFiltered = sidebarThreadFilter != .all
        let previous = sidebarState.snapshot
        sidebarReadQueue.async { [weak self] in
            let next = builder.build(
                sidebar: sidebar, hosts: hosts, details: details,
                selectedHostId: hostId, selectedAgentId: agentId, query: query, isFiltered: isFiltered
            )
            let changed = next != previous
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sidebarProjectionInFlight = false
                guard self.sidebarProjectionGeneration == generation else {
                    self.scheduleSidebarProjection()
                    return
                }
                if changed { self.sidebarState.applySnapshot(next) }
            }
        }
    }

    func pullSidebar() {
        guard let core else {
            sidebarRefreshDirty = false
            projectSidebarRows()
            return
        }
        sidebarRefreshInFlight = true
        sidebarRefreshDirty = false
        let req = FfiFleetSidebarRequest(
            sort: sidebarProjectSort.ffiValue,
            filter: sidebarThreadFilter.ffiValue,
            query: drawerSearchQuery,
            activeHostId: selectedHostId,
            activeAgentId: selectedAgentId,
            activeCwd: activeCwd
        )
        let previousSidebar = sidebarView
        sidebarReadQueue.async { [weak self] in
            let nextSidebar = core.fleetSidebarRequest(req: req)
            var previous = previousSidebar
            previous?.revision = nextSidebar.revision
            let changed = previous != nextSidebar
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sidebarRefreshInFlight = false
                if self.core === core, self.drawerSearchQuery == req.query,
                   self.selectedHostId == req.activeHostId, self.selectedAgentId == req.activeAgentId,
                   self.activeCwd == req.activeCwd,
                   self.sidebarProjectSort.ffiValue == req.sort, self.sidebarThreadFilter.ffiValue == req.filter {
                    self.sidebarAppliedQuery = req.query
                    if changed { self.sidebarView = nextSidebar }
                } else {
                    self.sidebarRefreshDirty = true
                }
                if self.sidebarRefreshDirty {
                    self.scheduleSidebarProjection()
                } else if self.sidebarUpstreamReads == 0 {
                    self.projectSidebarRows()
                }
            }
        }
    }

    public var otherHostsPendingApprovals: UInt32 {
        hosts.reduce(UInt32(0)) { total, host in
            host.hostId == selectedHostId ? total : OrbitNumericSafety.saturatingAdd(total, host.pendingApprovalCount)
        }
    }

    public func threadKey(hostId: String, agentId: String) -> String {
        "\(hostId)::\(agentId)"
    }

    public func isThreadPinned(hostId: String, agentId: String) -> Bool {
        (sidebarView?.pinnedConversations ?? []).contains {
            $0.hostId == hostId && $0.agent.agentId == agentId
        }
    }

    public func togglePinThread(hostId: String, agentId: String) {
        hapticLight()
        guard let core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                _ = core.togglePinAgent(hostId: hostId, agentId: agentId)
            }
            guard let self, self.core === core else { return }
            self.refreshSidebar()
        }
    }

    public func toggleProjectCollapsed(_ projectId: String) {
        let nextCollapsed: Bool
        if collapsedProjectIds.contains(projectId) {
            collapsedProjectIds.remove(projectId)
            nextCollapsed = false
        } else {
            collapsedProjectIds.insert(projectId)
            nextCollapsed = true
        }
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(collapsedProjectIds: [projectId: nextCollapsed])
        )
        hapticLight()
    }

    public var areAllProjectsCollapsed: Bool {
        let projectIds = Array(sidebarState.projectsById.keys)
        guard !projectIds.isEmpty else { return false }
        return projectIds.allSatisfy { collapsedProjectIds.contains($0) }
    }

    public func collapseOrExpandAllProjects() {
        let projectIds = Array(sidebarState.projectsById.keys)
        guard !projectIds.isEmpty else { return }
        let shouldCollapseAll = !areAllProjectsCollapsed
        var patch: [String: Bool] = [:]
        if shouldCollapseAll {
            for pid in projectIds {
                collapsedProjectIds.insert(pid)
                patch[pid] = true
            }
        } else {
            for pid in projectIds {
                collapsedProjectIds.remove(pid)
                patch[pid] = false
            }
        }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(collapsedProjectIds: patch))
        hapticLight()
    }

    public func hideProject(hostId: String, primaryCwd: String) {
        let key = "\(hostId)::\(OrbitPathLogic.normalizePath(primaryCwd))"
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(hiddenProjectKeys: [key: true]))
        hapticLight()
        showToast(OrbitL10n.tr("Project hidden"))
        refreshSidebar()
    }

    public func removeSidebarProject(_ project: FfiSidebarProjectGroup) {
        guard let core else { return }
        let hid = project.hostId
        let dirs = project.directories.isEmpty ? [project.primaryCwd] : project.directories
        let agentIds = Set(
            (project.conversations + project.unclassifiedConversations + project.workspaces.flatMap(\.conversations))
                .filter { $0.agent.archivedAtRfc3339 == nil }
                .map(\.agent.agentId)
        )
        let curatedWsIds = Set(
            project.workspaces
                .filter { $0.isCurated && !$0.workspaceId.isEmpty }
                .map(\.workspaceId)
        )
        var hiddenMap: [String: Bool] = [
            "\(hid)::\(OrbitPathLogic.normalizePath(project.primaryCwd))": true
        ]
        for dir in dirs {
            hiddenMap["\(hid)::\(OrbitPathLogic.normalizePath(dir))"] = true
        }
        if selectedHostId == hid, let selAgent = selectedAgentId, agentIds.contains(selAgent) {
            selectedAgentId = nil
            agentStage = nil
            agentStageHostId = nil
            agentStageScopeKey = nil
        }
        var removedPinnedIds = Set<String>()
        if let pinnedId = project.pinnedProjectId, !pinnedId.isEmpty {
            removedPinnedIds.insert(pinnedId)
        }
        for pinned in projects where pinned.hostId == hid {
            let matched = pinned.directories.contains { pDir in
                OrbitPathLogic.areCanonicalPathsEqual(project.primaryCwd, pDir)
                    || dirs.contains(where: { OrbitPathLogic.areCanonicalPathsEqual($0, pDir) })
            }
            if matched {
                removedPinnedIds.insert(pinned.projectId)
            }
        }
        let normActive = OrbitPathLogic.normalizePath(activeCwd)
        let activeMatchesRemovedDir = dirs.contains { dir in
            let normDir = OrbitPathLogic.normalizePath(dir)
            return OrbitPathLogic.areCanonicalPathsEqual(normDir, normActive)
                || (!normDir.isEmpty && normDir != "/" && normActive.hasPrefix(normDir + "/"))
        }
        if selectedHostId == hid, activeMatchesRemovedDir {
            let fallback = (sidebarView?.projects ?? []).first(where: {
                $0.id != project.id
                    && !$0.isHomeWorkspace
                    && hiddenMap["\($0.hostId)::\(OrbitPathLogic.normalizePath($0.primaryCwd))"] != true
            })
            startNewSessionDraft(cwd: fallback?.primaryCwd ?? "~", hostId: fallback?.hostId ?? hid)
        }
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(
                collapsedProjectIds: [project.id: false],
                hiddenProjectKeys: hiddenMap
            )
        )
        let pinnedIdsSnapshot = removedPinnedIds
        coreWriteQueue.async { [weak self] in
            for aid in agentIds {
                core.archiveAgent(hostId: hid, agentId: aid)
            }
            for wsId in curatedWsIds {
                core.archiveWorkspace(hostId: hid, workspaceId: wsId, keepAgentsUnclassified: false)
            }
            for pid in pinnedIdsSnapshot {
                try? core.removeProject(projectId: pid)
            }
            Task { @MainActor [weak self] in
                guard let self, self.core === core else { return }
                self.reloadFleet()
                self.reloadHostDetail(hid)
                self.refreshSidebar()
                self.showToast(OrbitL10n.tr("Removed project"))
            }
        }
    }

    public func renameSidebarProject(_ project: FfiSidebarProjectGroup, newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if let pinnedId = project.pinnedProjectId {
            renameProject(projectId: pinnedId, newName: clean, hostId: project.hostId)
        } else {
            let dirs = project.directories.isEmpty ? [project.primaryCwd] : project.directories
            mutateProject(successMessage: OrbitL10n.fmt("Renamed project to %@", clean)) { core in
                _ = try core.upsertProject(projectId: nil, hostId: project.hostId, name: clean, directories: dirs)
            }
        }
    }

    public func markAgentSeen(
        hostId: String,
        agentId: String,
        seq: UInt64,
        force: Bool = false,
        refreshSidebarAfter: Bool = true
    ) {
        let key = "\(hostId)::\(agentId)"
        guard OrbitAgentLogic.shouldDispatchMarkAgentSeen(
            lastMarkedSeq: lastMarkedSeenSeqByAgent[key],
            nextSeq: seq,
            force: force
        ) else {
            return
        }
        lastMarkedSeenSeqByAgent[key] = max(lastMarkedSeenSeqByAgent[key] ?? 0, seq)
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            core.markAgentSeen(hostId: hostId, agentId: agentId, seq: seq)
            if refreshSidebarAfter {
                Task { @MainActor [weak self] in
                    self?.refreshSidebar()
                }
            }
        }
    }

    public func markAgentUnread(hostId: String, agentId: String) {
        lastMarkedSeenSeqByAgent.removeValue(forKey: "\(hostId)::\(agentId)")
        hapticLight()
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            core.markAgentUnread(hostId: hostId, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.refreshSidebar()
            }
        }
    }

    public func markAgentRead(hostId: String, agentId: String, latestSeq: UInt64 = UInt64.max / 2) {
        let resolvedSeq = detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })?.latestSeq ?? latestSeq
        lastMarkedSeenSeqByAgent.removeValue(forKey: "\(hostId)::\(agentId)")
        markAgentSeen(hostId: hostId, agentId: agentId, seq: max(1, resolvedSeq), refreshSidebarAfter: true)
        hapticLight()
    }

    public func isThreadUnread(hostId: String, agent: FfiAgentCard) -> Bool {
        let isSelected = selectedHostId == hostId && selectedAgentId == agent.agentId && !isDraftNewSession
        if isSelected || agent.isForegroundRunning || agent.isAwaitingPermission {
            return false
        }
        if agent.attentionLabel == "manual_unread" || agent.attentionLabel == "error" {
            return true
        }
        if agent.isSessionInFlight {
            return false
        }
        if let conv = sidebarView?.pinnedConversations.first(where: {
            $0.hostId == hostId && $0.agent.agentId == agent.agentId
        }) {
            return conv.isUnread
        }
        for group in sidebarView?.projects ?? [] where group.hostId == hostId {
            if let conv = group.conversations.first(where: { $0.agent.agentId == agent.agentId }) {
                return conv.isUnread
            }
        }
        return false
    }

    public func catalog(for provider: FfiProviderKind) -> FfiProviderModelCatalog {
        if let found = selectedHostDetail?.providerCatalogs.first(where: { $0.provider == provider }),
           !found.models.isEmpty {
            return found
        }
        if let cached = cachedFallbackCatalogs.first(where: { $0.provider == provider }),
           !cached.models.isEmpty {
            return cached
        }
        return fallbackProviderCatalog(provider: provider)
    }

    /// Cache-only lookup (never runs synchronous UniFFI on `@MainActor`); use `resolvedModelSelectionAsync` for fresh queries.
    public func resolvedModelSelection(
        provider: FfiProviderKind,
        desiredModel: String?,
        desiredEffort: FfiReasoningEffort?
    ) -> FfiResolvedModelSelection? {
        let effortPart = desiredEffort.map { String(describing: $0) } ?? ""
        let queryKey = "\(selectedHostId ?? "")::\(provider)::\(desiredModel ?? "")::\(effortPart)"
        if resolvedModelSelectionKey == queryKey {
            return cachedResolvedModelSelection
        }
        return nil
    }

    public func resolvedModelSelectionAsync(
        provider: FfiProviderKind,
        desiredModel: String?,
        desiredEffort: FfiReasoningEffort?
    ) async -> FfiResolvedModelSelection? {
        guard let core else { return nil }
        let hid = selectedHostId
        return await runOnCoreRpcQueue(lane: .userInteractive) {
            core.resolveModelSelection(
                req: FfiModelSelectionRequest(
                    hostId: hid,
                    provider: provider,
                    desiredModel: desiredModel,
                    desiredEffort: desiredEffort
                )
            )
        }
    }

    public var activeModelSpec: FfiProviderModelSpec? {
        let cat = catalog(for: selectedProvider)
        if let modelId = selectedModel {
            return cat.models.first(where: { $0.id == modelId })
        }
        if let defId = cat.configuredDefaultModel {
            return cat.models.first(where: { $0.id == defId })
        }
        return cat.models.first(where: { $0.isDefault }) ?? cat.models.first
    }

    func currentResolvedModelSelectionKey() -> String {
        let effortPart = selectedEffort.map { String(describing: $0) } ?? ""
        return "\(selectedHostId ?? "")::\(selectedProvider)::\(selectedModel ?? "")::\(effortPart)"
    }

    func batchModelSelectionUpdates(_ updates: () -> Void) {
        let wasBatching = isBatchingModelSelection
        isBatchingModelSelection = true
        if !wasBatching {
            needsModelSelectionRefreshAfterBatch = false
        }
        updates()
        if !wasBatching {
            isBatchingModelSelection = false
            if needsModelSelectionRefreshAfterBatch {
                needsModelSelectionRefreshAfterBatch = false
                scheduleRefreshResolvedModelSelection()
            }
        }
    }

    public func scheduleRefreshResolvedModelSelection() {
        if isBatchingModelSelection {
            needsModelSelectionRefreshAfterBatch = true
            return
        }
        let hid = selectedHostId
        let provider = selectedProvider
        let model = selectedModel
        let effort = selectedEffort
        let key = currentResolvedModelSelectionKey()
        guard let core else {
            cachedResolvedModelSelection = nil
            resolvedModelSelectionKey = ""
            return
        }
        resolvedModelSelectionEpoch &+= 1
        let epoch = resolvedModelSelectionEpoch
        coreReadQueue.async { [weak self] in
            let resolved = core.resolveModelSelection(
                req: FfiModelSelectionRequest(
                    hostId: hid,
                    provider: provider,
                    desiredModel: model,
                    desiredEffort: effort
                )
            )
            Task { @MainActor [weak self] in
                guard let self,
                      self.resolvedModelSelectionEpoch == epoch,
                      self.currentResolvedModelSelectionKey() == key else {
                    return
                }
                self.resolvedModelSelectionKey = key
                self.cachedResolvedModelSelection = resolved
            }
        }
    }

    public var composerModelDisplayName: String {
        if resolvedModelSelectionKey == currentResolvedModelSelectionKey(),
           let resolved = cachedResolvedModelSelection {
            return resolved.selectedModelLabel
        }
        let cat = catalog(for: selectedProvider)
        return formatCatalogModelLabel(catalog: cat, rawModelId: selectedModel)
    }

    public var effectiveResolvedModelId: String? {
        if resolvedModelSelectionKey == currentResolvedModelSelectionKey(),
           let resolvedId = cachedResolvedModelSelection?.selectedModelId,
           !resolvedId.isEmpty {
            return resolvedId
        }
        return selectedModel
    }

    public var composerEffortDisplayLabel: String? {
        if resolvedModelSelectionKey == currentResolvedModelSelectionKey(),
           let resolved = cachedResolvedModelSelection {
            return resolved.selectedEffortLabel
        }
        let cat = catalog(for: selectedProvider)
        guard let spec = activeModelSpec else {
            guard let effort = selectedEffort else { return nil }
            return formatEffortLabel(effort: effort)
        }
        guard !spec.thinkingOptions.isEmpty else { return nil }
        guard let effort = resolveSupportedEffortForModel(
            spec: spec,
            desired: selectedEffort,
            catalogDefault: cat.configuredDefaultEffort
        ) else {
            return nil
        }
        return formatEffortLabel(effort: effort)
    }

    public var composerModelSummaryLabel: String {
        if let effortLabel = composerEffortDisplayLabel {
            return "\(composerModelDisplayName) \(effortLabel)"
        }
        return composerModelDisplayName
    }

    public var hasUploadingAttachments: Bool { attachmentReadiness(attachedContexts).hasUploading }
    public var hasFailedAttachments: Bool { attachmentReadiness(attachedContexts).hasFailed }
    public var canSubmitComposerWithAttachments: Bool { attachmentReadiness(attachedContexts).canSubmit }
    public var composerAttachmentWarning: String? { attachmentWarning(for: attachedContexts) }
    public var composerDraftScopeKey: String { currentComposerScopeKey() }

    func attachmentReadiness(_ contexts: [ComposerContextItem]) -> OrbitAttachmentReadinessLogic.Readiness {
        OrbitAttachmentReadinessLogic.evaluateReadiness(attachments: contexts.map { item in
            let path: String?
            let uploading: Bool
            switch item {
            case let .stagedImage(_, _, remotePath, _, _, pending),
                 let .stagedFile(_, _, remotePath, _, pending):
                path = remotePath
                uploading = pending
            default:
                return .ready
            }
            if uploading { return .uploading }
            return path?.isEmpty == false ? .ready : .failed
        })
    }

    func attachmentWarning(for contexts: [ComposerContextItem]) -> String? {
        let readiness = attachmentReadiness(contexts)
        if readiness.hasFailed { return OrbitL10n.tr("Retry or remove failed attachments before sending.") }
        if readiness.hasUploading { return OrbitL10n.tr("Waiting for attachment upload…") }
        return nil
    }

    func checkComposerAttachments(_ contexts: [ComposerContextItem]) -> Bool {
        guard let warning = attachmentWarning(for: contexts) else { return true }
        showToast(warning, isWarning: true)
        return false
    }

    public var hasComposerPayload: Bool {
        let hasText = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !attachedContexts.isEmpty || !quotedDiffSnippets.isEmpty || slashDirective != nil
        return hasText || hasAttachments
    }

    public var canSubmitComposer: Bool {
        guard selectedHostId != nil, canSubmitComposerWithAttachments else { return false }
        let hasText = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !attachedContexts.isEmpty || !quotedDiffSnippets.isEmpty
        if slashDirective == .review || slashDirective == .compact || slashDirective == .goal {
            return true
        }
        return hasText || hasAttachments
    }
}
