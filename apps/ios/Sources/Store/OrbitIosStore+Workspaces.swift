import Foundation
import SwiftUI

extension OrbitIosStore {
    // MARK: - Mission Workspaces, Peers, Board, Events & Auto-Organize

    var composerWorkspaceId: String? {
        if let workspaceId = activeAgent?.workspaceId, !workspaceId.isEmpty { return workspaceId }
        return draftWorkspaceId
    }

    public var activeWorkspace: FfiWorkspaceSummary? {
        guard let detail = detail(forHostId: selectedHostId) else { return nil }
        if let agent = activeAgent, !agent.workspaceId.isEmpty {
            return detail.workspaces.first(where: { $0.workspaceId == agent.workspaceId })
        }
        if let draftWs = draftWorkspaceId {
            return detail.workspaces.first(where: { $0.workspaceId == draftWs })
        }
        return nil
    }

    /// Canonically ordered, non-subagent, non-archived workspace members matching Desktop
    /// `resolveWorkspaceDirectoryModel` (`#182`, `#186`, C7).
    public func workspaceMembers(hostId: String, workspaceId: String) -> [FfiAgentCard] {
        guard !hostId.isEmpty, !workspaceId.isEmpty,
              let detail = detail(forHostId: hostId) else { return [] }
        let filtered = detail.agents.filter { ag in
            ag.workspaceId == workspaceId
                && ag.archivedAtRfc3339 == nil
                && !ag.isPersonalRouter
                && !OrbitWorkspaceNavigationLogic.isSubagentCard(
                    parentAgentId: ag.parentAgentId,
                    sessionTierLabel: ag.labels["orbit.session_tier"]
                )
        }
        let sorted = filtered.sorted { lhs, rhs in
            let lt = lhs.lastHumanPromptAtRfc3339 ?? lhs.updatedAtRfc3339
            let rt = rhs.lastHumanPromptAtRfc3339 ?? rhs.updatedAtRfc3339
            if lt != rt { return lt > rt }
            return lhs.updatedAtRfc3339 > rhs.updatedAtRfc3339
        }
        if sidebarProjectSort == .manual,
           let manualIds = threadManualOrder["ws:\(hostId)::\(workspaceId)"],
           !manualIds.isEmpty,
           sorted.count > 1 {
            var rank: [String: Int] = [:]
            rank.reserveCapacity(manualIds.count)
            for (idx, id) in manualIds.enumerated() where rank[id] == nil {
                rank[id] = idx
            }
            return sorted.enumerated().sorted { lhs, rhs in
                let lr = rank[lhs.element.agentId] ?? Int.max
                let rr = rank[rhs.element.agentId] ?? Int.max
                if lr != rr { return lr < rr }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }
        return sorted
    }

    public var activeWorkspacePeers: [FfiAgentCard] {
        guard let ws = activeWorkspace,
              let hid = selectedHostId else { return [] }
        return workspaceMembers(hostId: hid, workspaceId: ws.workspaceId)
    }

    /// Opens the primary / last-visited session inside a curated workspace, or starts a new
    /// blank draft in that workspace when empty (Desktop `#182` parity, fixes C4 & C6).
    public func openWorkspacePrimarySession(hostId: String, workspaceId: String) {
        let members = workspaceMembers(hostId: hostId, workspaceId: workspaceId)
        let ws = detail(forHostId: hostId)?.workspaces.first(where: { $0.workspaceId == workspaceId })
        let activeId = (selectedHostId == hostId && !isDraftNewSession) ? selectedAgentId : nil
        let lastVisited = lastSelectedAgentByWorkspace["\(hostId)::\(workspaceId)"]
        var signals: [String: OrbitWorkspaceNavigationLogic.SessionSignalKind] = [:]
        for ag in members {
            let unread = isThreadUnread(hostId: hostId, agent: ag)
            signals[ag.agentId] = OrbitWorkspaceNavigationLogic.resolveSessionSignal(
                isAwaitingPermission: ag.isAwaitingPermission,
                statusLabel: ag.statusLabel,
                attentionLabel: ag.attentionLabel,
                isForegroundRunning: ag.isForegroundRunning,
                isAsyncWorkRunning: ag.isAsyncWorkRunning,
                isTimerWaiting: ag.isTimerWaiting,
                isUnread: unread,
                isWorktree: ag.worktreeBranch != nil || ws?.isWorktree == true
            )
        }
        if let entryId = OrbitWorkspaceNavigationLogic.resolveWorkspaceEntryAgentId(
            memberIds: members.map(\.agentId),
            lastVisitedId: lastVisited,
            activeAgentId: activeId,
            signalsByAgentId: signals
        ) {
            selectAgent(hostId: hostId, agentId: entryId)
        } else {
            startNewSessionDraft(
                cwd: ws?.cwd ?? activeCwd,
                workspaceId: workspaceId,
                hostId: hostId
            )
        }
    }

    /// Chrome-style close/archive on TopBar session tabs & Directory rows with adjacent-tab focus (`#186`).
    public func archiveWorkspaceMemberWithAdjacentFocus(
        hostId: String,
        workspaceId: String,
        agentId: String
    ) {
        let members = workspaceMembers(hostId: hostId, workspaceId: workspaceId)
        let nextAgentId = OrbitWorkspaceNavigationLogic.resolveNextWorkspaceMemberAfterArchive(
            orderedMemberIds: members.map(\.agentId),
            archivedAgentId: agentId,
            selectedAgentId: selectedHostId == hostId ? selectedAgentId : nil
        )
        archiveSession(agentId, hostId: hostId)
        if let nextAgentId {
            selectAgent(hostId: hostId, agentId: nextAgentId)
        }
    }

    public func resetAgentToAutoTitle(hostId: String, agentId: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.updateAgentFull(
                hostId: hostId,
                agentId: agentId,
                labels: ["orbit.title_locked": "0"]
            )
            switch outcome {
            case .success:
                self.hapticLight()
                self.reloadHostDetail(hostId)
                self.refreshSidebar()
                self.showToast(OrbitL10n.tr("Reset to auto-title"))
            case .stale:
                break
            case let .failure(message):
                self.hapticWarning()
                self.showToast(message, isWarning: true)
            }
        }
    }

    public var activePendingSubagentApprovals: [FfiAgentCard] {
        activeManagedSubagents.filter { $0.isAwaitingPermission }
    }

    public var activeProjectGroup: FfiSidebarProjectGroup? {
        guard let hid = selectedHostId else { return nil }
        let groups = (sidebarView?.projects ?? []).filter { $0.hostId == hid }
        if let agent = activeAgent {
            if let matched = groups.first(where: { g in
                g.conversations.contains(where: { $0.agent.agentId == agent.agentId })
                    || g.workspaces.contains(where: { $0.workspaceId == agent.workspaceId })
            }) {
                return matched
            }
        }
        return groups.first(where: { g in
            OrbitPathLogic.areCanonicalPathsEqual(g.primaryCwd, activeCwd)
                || g.directories.contains(where: { OrbitPathLogic.areCanonicalPathsEqual($0, activeCwd) })
        })
    }

    public var activeProjectRoot: String {
        activeWorkspace?.projectRoot ?? activeProjectGroup?.primaryCwd ?? activeCwd
    }

    /// C13: Matches nested-directory curated workspaces and sorts by most recent human prompt.
    public func curatedWorkspaces(forHostId hostId: String, rootCwd: String) -> [FfiWorkspaceSummary] {
        guard let detail = detail(forHostId: hostId) else { return [] }
        let normRoot = OrbitPathLogic.normalizePath(rootCwd)
        guard !normRoot.isEmpty else { return [] }
        let matched = detail.workspaces.filter { ws in
            guard ws.isCurated else { return false }
            let wRoot = OrbitPathLogic.normalizePath(ws.projectRoot ?? ws.sourceCwd ?? ws.cwd)
            let wCwd = OrbitPathLogic.normalizePath(ws.cwd)
            return wRoot == normRoot
                || wCwd == normRoot
                || wRoot.hasPrefix("\(normRoot)/")
                || normRoot.hasPrefix("\(wRoot)/")
        }
        var latestPromptByWs: [String: String] = [:]
        for ag in detail.agents where ag.archivedAtRfc3339 == nil && !ag.workspaceId.isEmpty {
            let ts = ag.lastHumanPromptAtRfc3339 ?? ag.updatedAtRfc3339
            if ts > (latestPromptByWs[ag.workspaceId] ?? "") {
                latestPromptByWs[ag.workspaceId] = ts
            }
        }
        return matched.sorted { lhs, rhs in
            let lt = latestPromptByWs[lhs.workspaceId] ?? ""
            let rt = latestPromptByWs[rhs.workspaceId] ?? ""
            if lt != rt { return lt > rt }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    public var activeProjectCuratedWorkspaces: [FfiWorkspaceSummary] {
        guard let hid = selectedHostId else { return [] }
        return curatedWorkspaces(forHostId: hid, rootCwd: activeProjectRoot)
    }

    /// Pure in-memory board lookup (never spawns FFI tasks during SwiftUI `body`).
    public func workspaceBoard(for workspaceId: String, hostId: String? = nil) -> FfiWorkspaceBoardSnapshot? {
        let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hid = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
        guard let hid, !hid.isEmpty, !workspaceId.isEmpty else { return nil }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        if let snap = detail(forHostId: hid)?.workspaceBoards[workspaceId] {
            return snap
        }
        return workspaceBoardsCache[key]
    }

    public func scheduleWorkspaceBoardRefresh(for workspaceId: String, hostId: String, force: Bool = false) {
        guard let core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        let key = WorkspaceEventsKey(hostId: hostId, workspaceId: workspaceId)
        if !force {
            if detail(forHostId: hostId)?.workspaceBoards[workspaceId] != nil
                || workspaceBoardsCache[key] != nil
                || absentWorkspaceBoardKeys.contains(key) {
                return
            }
        }
        guard !inflightWorkspaceBoardKeys.contains(key) else { return }
        inflightWorkspaceBoardKeys.insert(key)
        Task { @MainActor [weak self] in
            let snap: FfiWorkspaceBoardSnapshot? = await self?.runOnCoreRpcQueue {
                core.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
            } ?? nil
            guard let self else { return }
            self.inflightWorkspaceBoardKeys.remove(key)
            guard self.core === core, self.hosts.contains(where: { $0.hostId == hostId }) else { return }
            if let snap {
                self.absentWorkspaceBoardKeys.remove(key)
                if self.workspaceBoardsCache[key] != snap {
                    self.workspaceBoardsCache[key] = snap
                }
            } else {
                // Negative-cache tombstone so workspaces without `BOARD.md` never re-query in loops.
                self.absentWorkspaceBoardKeys.insert(key)
            }
        }
    }

    /// Pure in-memory workspace events lookup (never spawns FFI tasks or mutates recency during SwiftUI `body`).
    public func workspaceEvents(for workspaceId: String, hostId: String? = nil) -> [FfiWorkspaceEvent] {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty else { return [] }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        return detail(forHostId: hid)?.workspaceEvents[workspaceId] ?? workspaceEventsCache[key] ?? []
    }

    /// Pure in-memory conflict count lookup (never spawns FFI tasks during SwiftUI `body`).
    public func cachedWorkspaceConflictCount(for workspaceId: String, hostId: String? = nil) -> Int {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty else { return 0 }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        return workspaceConflictCounts[key] ?? 0
    }

    func touchWorkspaceEvents(_ key: WorkspaceEventsKey) {
        workspaceEventRecency.removeAll { $0 == key }
        workspaceEventRecency.append(key)
    }

    public func scheduleWorkspaceEventsRefresh(for workspaceId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId, !hid.isEmpty else { return }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        let now = ProcessInfo.processInfo.systemUptime
        guard workspaceEventReads[key] == nil, now - (workspaceEventReadAt[key] ?? -.infinity) >= 1 else { return }
        let token = UUID()
        workspaceEventReads[key] = token
        coreReadQueue.async { [weak self] in
            let events = core.workspaceEvents(hostId: hid, workspaceId: workspaceId)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.workspaceEventReads[key] == token else { return }
                self.workspaceEventReads.removeValue(forKey: key)
                guard self.core === core else { return }
                self.workspaceEventReadAt[key] = ProcessInfo.processInfo.systemUptime
                self.touchWorkspaceEvents(key)
                let visibleEvents = self.detail(forHostId: hid)?.workspaceEvents[workspaceId] ?? events
                let allPeersIdle = Self.areWorkspacePeersIdle(
                    agents: self.detail(forHostId: hid)?.agents ?? [],
                    workspaceId: workspaceId
                )
                self.workspaceConflictCounts[key] = Self.activeWorkspaceConflicts(
                    from: visibleEvents,
                    allPeersIdle: allPeersIdle
                ).count
                var nextCache = self.workspaceEventsCache
                nextCache[key] = events
                if self.workspaceEventRecency.count > 64 {
                    let old = self.workspaceEventRecency.removeFirst()
                    self.workspaceEventReadAt.removeValue(forKey: old)
                    if self.detail(forHostId: old.hostId)?.workspaceEvents[old.workspaceId] == nil {
                        self.workspaceConflictCounts.removeValue(forKey: old)
                    }
                    nextCache.removeValue(forKey: old)
                }
                if self.workspaceEventsCache != nextCache { self.workspaceEventsCache = nextCache }
            }
        }
    }

    public static func areWorkspacePeersIdle(agents: [FfiAgentCard], workspaceId: String) -> Bool {
        let activePeers = agents.filter {
            $0.workspaceId == workspaceId && $0.archivedAtRfc3339 == nil
        }
        return activePeers.allSatisfy { ag in
            !ag.isRunning && !ag.isAwaitingPermission && !ag.hasPendingAsyncWork
        }
    }

    public static func activeWorkspaceConflicts(
        from events: [FfiWorkspaceEvent],
        boardResetSeq: UInt64 = 0,
        allPeersIdle: Bool = false,
        nowMs: Int64? = nil
    ) -> [FfiWorkspaceEvent] {
        guard !events.isEmpty else { return [] }
        let inputs: [OrbitWorkspaceConflictLogic.EventInput] = events.enumerated().map { idx, ev in
            let kind: OrbitWorkspaceConflictLogic.EventKind
            switch ev.kind {
            case .conflictWarning: kind = .conflictWarning
            case .conflictResolved: kind = .conflictResolved
            case .boardUpdated: kind = .boardUpdated
            default: kind = .other
            }
            return OrbitWorkspaceConflictLogic.EventInput(
                index: idx,
                seq: ev.seq,
                kind: kind,
                summary: ev.summary,
                filePath: ev.filePath,
                createdAtRfc3339: ev.createdAtRfc3339
            )
        }
        let effectiveNowMs = nowMs ?? OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: Date().timeIntervalSince1970)
        let indices = OrbitWorkspaceConflictLogic.activeConflictIndices(
            from: inputs,
            boardResetSeq: boardResetSeq,
            nowMs: effectiveNowMs,
            allPeersIdle: allPeersIdle
        )
        return indices.map { events[$0] }
    }

    public func activeWorkspaceConflicts(for workspaceId: String, hostId: String? = nil) -> [FfiWorkspaceEvent] {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = (explicit?.isEmpty == false) ? explicit : selectedHostId, !hid.isEmpty else {
            return []
        }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        let detailSnap = detail(forHostId: hid)
        let events = detailSnap?.workspaceEvents[workspaceId] ?? workspaceEventsCache[key] ?? []
        let allPeersIdle = Self.areWorkspacePeersIdle(agents: detailSnap?.agents ?? [], workspaceId: workspaceId)
        return Self.activeWorkspaceConflicts(
            from: events,
            allPeersIdle: allPeersIdle
        )
    }

    public var activeWorkspaceConflictEvents: [FfiWorkspaceEvent] {
        guard let ws = activeWorkspace else { return [] }
        return activeWorkspaceConflicts(for: ws.workspaceId, hostId: selectedHostId)
    }

    public func resolveWorkspaceConflict(
        workspaceId: String,
        filePath: String? = nil,
        resolution: String? = nil,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost, !hid.isEmpty else { return }
        let cleanFile = filePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanResolution = resolution?.trimmingCharacters(in: .whitespacesAndNewlines)
        coreWriteQueue.async {
            core.resolveWorkspaceConflict(
                hostId: hid,
                workspaceId: workspaceId,
                filePath: (cleanFile?.isEmpty == false) ? cleanFile : nil,
                resolution: (cleanResolution?.isEmpty == false) ? cleanResolution : nil
            )
            core.fetchWorkspaceEvents(hostId: hid, workspaceId: workspaceId, limit: 60)
        }
        hapticLight()
        showToast(OrbitL10n.tr("Conflict alert cleared"))
    }

    public func organizeStatus(forProjectRoot root: String, hostId: String? = nil) -> FfiWorkspaceOrganizeStatus? {
        let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hid = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
        guard let hid, let map = detail(forHostId: hid)?.workspaceOrganizeStatus else { return nil }
        if let direct = map[root] { return direct }
        return map.first(where: { OrbitPathLogic.areCanonicalPathsEqual($0.key, root) })?.value
    }

    public func toggleWorkspaceCollapsed(_ workspaceId: String) {
        let nextCollapsed: Bool
        if expandedWorkspaceIds.contains(workspaceId) {
            expandedWorkspaceIds.remove(workspaceId)
            collapsedWorkspaceIds.insert(workspaceId)
            nextCollapsed = true
        } else {
            expandedWorkspaceIds.insert(workspaceId)
            collapsedWorkspaceIds.remove(workspaceId)
            nextCollapsed = false
        }
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(collapsedWorkspaceIds: [workspaceId: nextCollapsed])
        )
        hapticLight()
    }

    public func toggleInboxCollapsed(projectId: String, currentlyCollapsed: Bool) {
        if currentlyCollapsed {
            collapsedInboxProjectIds.remove(projectId)
            collapsedInboxProjectIds.insert("expanded::\(projectId)")
        } else {
            collapsedInboxProjectIds.remove("expanded::\(projectId)")
            collapsedInboxProjectIds.insert(projectId)
        }
        hapticLight()
    }

    public func isInboxCollapsed(for project: FfiSidebarProjectGroup) -> Bool {
        if collapsedInboxProjectIds.contains("expanded::\(project.id)") {
            return false
        }
        if collapsedInboxProjectIds.contains(project.id) {
            return true
        }
        // Auto-expand if there are no curated workspaces or active agent is inside inbox
        let hasActiveInInbox = project.unclassifiedConversations.contains {
            !isDraftNewSession && $0.hostId == selectedHostId && $0.agent.agentId == selectedAgentId
        }
        if hasActiveInInbox || project.workspaces.isEmpty {
            return false
        }
        return true
    }

    public func fetchWorkspaceBoardAndEvents(_ workspaceId: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        absentWorkspaceBoardKeys.remove(WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId))
        coreWriteQueue.async {
            core.fetchWorkspaceBoard(hostId: hid, workspaceId: workspaceId)
            core.fetchWorkspaceEvents(hostId: hid, workspaceId: workspaceId, limit: 60)
        }
    }

    public func updateWorkspaceBoard(
        workspaceId: String,
        content: String,
        section: String? = nil,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        absentWorkspaceBoardKeys.remove(WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId))
        coreWriteQueue.async {
            core.updateWorkspaceBoard(
                hostId: hid,
                workspaceId: workspaceId,
                content: content,
                section: section,
                updatedBy: "user"
            )
        }
        hapticLight()
        showToast(OrbitL10n.tr("Board updated"))
    }

    public func createMissionWorkspace(
        sourceCwd: String,
        title: String,
        missionGoal: String?,
        useWorktree: Bool,
        moveAgentId: String? = nil,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanGoal = missionGoal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedGoal = (cleanGoal?.isEmpty == false) ? cleanGoal : nil
        if let moveId = moveAgentId {
            let previousWorkspaceId = detail(forHostId: hid)?.agents.first(where: { $0.agentId == moveId })?.workspaceId
            coreWriteQueue.async {
                core.moveAgentToWorkspaceV2(
                    hostId: hid,
                    agentId: moveId,
                    targetWorkspaceId: nil,
                    newWorkspaceTitle: cleanTitle,
                    makeUnclassified: false
                )
            }
            if let goalToApply = normalizedGoal {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for attempt in 0..<4 {
                        self.reloadHostDetail(hid)
                        let targetDetail = self.detail(forHostId: hid)
                        if let createdWsId = targetDetail?.agents.first(where: {
                            $0.agentId == moveId && $0.workspaceId != previousWorkspaceId
                        })?.workspaceId ?? targetDetail?.workspaces.first(where: {
                            $0.title == cleanTitle
                        })?.workspaceId {
                            if let activeCore = self.core {
                                self.coreWriteQueue.async {
                                    activeCore.updateWorkspaceGoal(hostId: hid, workspaceId: createdWsId, goal: goalToApply)
                                }
                            }
                            break
                        }
                        if attempt < 3 {
                            try? await Task.sleep(nanoseconds: 180_000_000)
                            guard !Task.isCancelled else { return }
                        }
                    }
                }
            }
            hapticSuccess()
            showToast(OrbitL10n.fmt("Created \"%@\"", cleanTitle))
            return
        }
        coreWriteQueue.async {
            core.createMissionWorkspace(
                hostId: hid,
                sourceCwd: sourceCwd,
                title: cleanTitle,
                missionGoal: normalizedGoal,
                useWorktree: useWorktree,
                worktreeBranch: nil,
                baseRef: nil
            )
        }
        hapticSuccess()
        showToast(OrbitL10n.fmt("Created workspace \"%@\"", cleanTitle))
    }

    public func renameWorkspace(hostId: String, workspaceId: String, title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let core, !clean.isEmpty else { return }
        coreWriteQueue.async {
            core.renameWorkspace(hostId: hostId, workspaceId: workspaceId, title: clean)
        }
        hapticLight()
        showToast(OrbitL10n.tr("Renamed workspace"))
    }

    public func updateWorkspaceGoal(workspaceId: String, goal: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        coreWriteQueue.async {
            core.updateWorkspaceGoal(
                hostId: hid,
                workspaceId: workspaceId,
                goal: trimmedGoal
            )
        }
        hapticLight()
        showToast(OrbitL10n.tr("Updated mission goal"))
    }

    public func clearStageIfActiveWorkspaceArchived(hostId: String, workspaceId: String) {
        guard selectedHostId == hostId, activeWorkspace?.workspaceId == workspaceId else { return }
        let archivedWs = detail(forHostId: hostId)?.workspaces.first(where: { $0.workspaceId == workspaceId })
        selectedAgentId = nil
        agentStage = nil
        agentStageHostId = nil
        agentStageScopeKey = nil
        if let wsCwd = archivedWs?.cwd, !wsCwd.isEmpty {
            let fallback = projects.first(where: {
                $0.hostId == hostId && $0.directories.contains(where: { wsCwd.hasPrefix($0) })
            })?.directories.first ?? "~"
            if activeCwd.contains("/worktrees/") || OrbitPathLogic.areCanonicalPathsEqual(activeCwd, wsCwd) {
                activeCwd = fallback
            }
        }
    }

    public func archiveWorkspace(_ workspaceId: String, keepAgentsUnclassified: Bool) {
        guard let core, let hid = selectedHostId else { return }
        coreWriteQueue.async { [weak self] in
            core.archiveWorkspace(
                hostId: hid,
                workspaceId: workspaceId,
                keepAgentsUnclassified: keepAgentsUnclassified
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        if !keepAgentsUnclassified {
            clearStageIfActiveWorkspaceArchived(hostId: hid, workspaceId: workspaceId)
        }
        hapticMedium()
        showToast(keepAgentsUnclassified ? OrbitL10n.tr("Dissolved workspace") : OrbitL10n.tr("Archived workspace"))
    }

    public func mergeWorkspaces(
        sourceWorkspaceId: String,
        targetWorkspaceId: String,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost, sourceWorkspaceId != targetWorkspaceId else { return }
        coreWriteQueue.async { [weak self] in
            core.mergeWorkspaces(
                hostId: hid,
                sourceWorkspaceId: sourceWorkspaceId,
                targetWorkspaceId: targetWorkspaceId
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticSuccess()
        showToast(OrbitL10n.tr("Merged workspaces"))
    }

    public func moveAgentToWorkspace(
        agentId: String,
        targetWorkspaceId: String?,
        newWorkspaceTitle: String? = nil,
        makeUnclassified: Bool = false,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async { [weak self] in
            core.moveAgentToWorkspaceV2(
                hostId: hid,
                agentId: agentId,
                targetWorkspaceId: targetWorkspaceId,
                newWorkspaceTitle: newWorkspaceTitle,
                makeUnclassified: makeUnclassified
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticLight()
        if makeUnclassified {
            showToast(OrbitL10n.tr("Moved to Unassigned"))
        } else if let title = newWorkspaceTitle, !title.isEmpty {
            showToast(OrbitL10n.fmt("Moved to \"%@\"", title))
        } else {
            showToast(OrbitL10n.tr("Moved conversation"))
        }
    }

    public func organizeProjectWorkspaces(
        projectRoot: String,
        agentIds: [String] = [],
        autoApply: Bool = true,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async {
            core.organizeProjectWorkspaces(
                hostId: hid,
                projectRoot: projectRoot,
                agentIds: agentIds,
                autoApply: autoApply
            )
        }
        hapticLight()
        showToast(agentIds.count == 1 ? OrbitL10n.tr("AI classifying conversation…") : OrbitL10n.tr("AI organizing workspaces…"))
    }

    public func summarizeAgent(_ agentId: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async {
            core.summarizeAgent(hostId: hid, agentId: agentId)
        }
        hapticLight()
        showToast(OrbitL10n.tr("Generating AI summary…"))
    }

    public func dismissClusterSuggestion(_ agentId: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async {
            core.dismissClusterSuggestion(hostId: hid, agentId: agentId)
        }
        hapticLight()
    }

    public func updateAgentIdentity(
        hostId: String,
        agentId: String,
        handle: String? = nil,
        title: String? = nil,
        taskSummary: String? = nil,
        lockHandle: Bool = false,
        lockTitle: Bool = false
    ) {
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            core.updateAgentIdentity(
                hostId: hostId,
                agentId: agentId,
                handle: handle,
                title: title,
                taskSummary: taskSummary,
                lockHandle: lockHandle,
                lockTitle: lockTitle
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hostId)
                self?.refreshSidebar()
            }
        }
        hapticLight()
        showToast(OrbitL10n.tr("Updated session"))
    }

    public func spawnWorkspacePeer(
        workspaceId: String,
        provider: FfiProviderKind,
        model: String?,
        effort: FfiReasoningEffort?,
        mode: FfiSessionMode,
        handle: String?,
        initialPrompt: String,
        useWorktree: Bool,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        let ws = detail(forHostId: hid)?.workspaces.first(where: { $0.workspaceId == workspaceId })
        let cwd = ws?.cwd ?? (hid == selectedHostId ? activeCwd : "~")
        let cleanHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = FfiSpawnWorkspacePeerRequest(
            hostId: hid,
            workspaceId: workspaceId,
            cwd: cwd,
            extraDirs: hid == selectedHostId ? activeExtraDirs : [],
            provider: provider,
            acpAgentId: nil,
            model: model,
            effort: effort,
            fastMode: nil,
            mode: mode,
            initialPrompt: initialPrompt,
            worktreeBranch: useWorktree ? "auto" : nil,
            handle: (cleanHandle?.isEmpty == false) ? cleanHandle : nil,
            profileId: nil
        )
        coreWriteQueue.async { [weak self] in
            let newId = core.spawnWorkspacePeer(req: req)
            Task { @MainActor [weak self] in
                guard let self,
                      self.core === core,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                if !newId.isEmpty {
                    self.selectAgent(hostId: hid, agentId: newId)
                    self.reloadHostDetail(hid)
                }
                self.hapticSuccess()
                self.showToast(OrbitL10n.tr("Spawned workspace peer"))
            }
        }
    }

    public func unarchiveAgent(_ agentId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId else { return }
        if pendingArchiveUndo?.agentId == agentId && pendingArchiveUndo?.hostId == hid {
            pendingArchiveUndo = nil
        }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.unarchiveAgent(hostId: hid, agentId: agentId)
            }
            guard let self, self.core === core else { return }
            self.reloadHostDetail(hid)
            self.refreshSidebar()
        }
        hapticSuccess()
        showToast(OrbitL10n.tr("Conversation restored"))
    }

    public func deleteAgentPermanently(_ agentId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId else { return }
        if let scope = OrbitAgentLogic.stageScopeKey(hostId: hid, agentId: agentId) {
            stageState.evictCachedSession(scopeKey: scope)
        }
        if selectedAgentId == agentId && selectedHostId == hid {
            selectedAgentId = nil
            agentStage = nil
            agentStageHostId = nil
            agentStageScopeKey = nil
        }
        coreWriteQueue.async { [weak self] in
            core.deleteAgent(hostId: hid, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticMedium()
        showToast(OrbitL10n.tr("Conversation deleted"))
    }

    public func detachAgent(_ agentId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId else { return }
        coreWriteQueue.async { [weak self] in
            core.detachAgent(hostId: hid, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticLight()
        showToast(OrbitL10n.tr("Detached as standalone session"))
    }

    public func resolveChildPermission(
        childHostId: String?,
        childAgentId: String,
        requestId: String,
        decision: String
    ) {
        let resolvedHost = (childHostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? childHostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        guard let hid = resolvedHost, let core else { return }
        resolvedChildDecisionsByRequestId[requestId] = decision
        hapticMedium()
        showToast(OrbitL10n.fmt("Sent decision: %@", OrbitFormatters.decisionLabel(decision)))
        coreWriteQueue.async { [weak self] in
            core.resolvePermission(
                hostId: hid,
                agentId: childAgentId,
                permissionRequestId: requestId,
                decision: decision
            )
            Task { @MainActor [weak self] in
                guard let self,
                      self.core === core,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                self.reloadHostDetail(hid)
                self.timelineChangedSubject.send((hostId: hid, agentId: childAgentId))
                self.refreshGlobalPendingDecisions()
            }
        }
    }

    @discardableResult
    public func resolveChildPermissionAsync(
        hostId: String?,
        agentId: String,
        requestId: String,
        decision: String
    ) async -> Bool {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = (explicit?.isEmpty == false) ? explicit : selectedHostId,
              !hid.isEmpty,
              let core else { return false }
        resolvedChildDecisionsByRequestId[requestId] = decision
        hapticMedium()
        showToast(OrbitL10n.fmt("Sent decision: %@", OrbitFormatters.decisionLabel(decision)))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            coreWriteQueue.async {
                core.resolvePermission(
                    hostId: hid,
                    agentId: agentId,
                    permissionRequestId: requestId,
                    decision: decision
                )
                continuation.resume()
            }
        }
        guard self.core === core, hosts.contains(where: { $0.hostId == hid }) else { return false }
        reloadHostDetail(hid)
        timelineChangedSubject.send((hostId: hid, agentId: agentId))
        refreshGlobalPendingDecisions()
        return true
    }

    // MARK: - Git Repos Inspection (Non-Git Guard & Nested Repo Picker)

    public func gitReposInspection(for path: String) -> FfiGitReposInspection? {
        if let map = selectedHostDetail?.gitReposByCwd {
            if let direct = map[path] { return direct }
            if let matched = map.first(where: { OrbitPathLogic.areCanonicalPathsEqual($0.key, path) }) {
                return matched.value
            }
        }
        guard let hid = selectedHostId, !path.isEmpty else { return nil }
        let cacheKey = "\(hid)::\(path)"
        if let cached = gitReposInspectionCache[cacheKey] {
            return cached
        }
        // Cache-only getter: avoid blocking @MainActor in synchronous UniFFI during view `body`.
        if let core, !inflightGitReposInspectionKeys.contains(cacheKey) {
            inflightGitReposInspectionKeys.insert(cacheKey)
            stageReadQueue.async { [weak self] in
                let result = core.gitReposInspection(hostId: hid, path: path)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.inflightGitReposInspectionKeys.remove(cacheKey)
                    if let result {
                        if self.gitReposInspectionCache.count >= 48 {
                            self.gitReposInspectionCache.removeAll(keepingCapacity: true)
                        }
                        if self.gitReposInspectionCache[cacheKey] != result {
                            self.gitReposInspectionCache[cacheKey] = result
                            self.objectWillChange.send()
                        }
                    }
                }
            }
        }
        return nil
    }

    public func requestGitReposInspection(for path: String) {
        guard let core, let hid = selectedHostId, !path.isEmpty, path != "~" else { return }
        let dirs = activeExtraDirs
        coreWriteQueue.async {
            core.requestGitReposInspection(hostId: hid, path: path, extraDirs: dirs)
        }
    }

}
