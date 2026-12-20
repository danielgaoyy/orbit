import Foundation
import SwiftUI

extension OrbitIosStore {
    // MARK: - Subagents (Managed & Provider Native)

    public var activeManagedSubagentsWithHost: [(hostId: String, agent: FfiAgentCard)] {
        guard let hid = selectedHostId, let aid = selectedAgentId else { return [] }
        var sources: [(String, FfiHostDetail)] = []
        if let cur = currentHostDetail {
            sources.append((cur.host.hostId, cur))
        }
        for (childHostId, detail) in hostDetailsByHostId where childHostId != currentHostDetail?.host.hostId {
            sources.append((childHostId, detail))
        }
        var seen = Set<String>()
        var children: [(hostId: String, agent: FfiAgentCard)] = []
        for (childHostId, detail) in sources {
            for ag in detail.agents {
                guard (ag.parentHostId ?? childHostId) == hid,
                      ag.parentAgentId == aid,
                      ag.archivedAtRfc3339 == nil else { continue }
                let key = "\(childHostId)::\(ag.agentId)"
                if seen.insert(key).inserted {
                    children.append((hostId: childHostId, agent: ag))
                }
            }
        }
        return children
    }

    public var activeManagedSubagents: [FfiAgentCard] {
        activeManagedSubagentsWithHost.map(\.agent)
    }

    public var archivedManagedSubagentIds: Set<String> {
        var sources: [(String, FfiHostDetail)] = []
        if let cur = currentHostDetail {
            sources.append((cur.host.hostId, cur))
        }
        for (childHostId, detail) in hostDetailsByHostId where childHostId != currentHostDetail?.host.hostId {
            sources.append((childHostId, detail))
        }
        let selectedHid = selectedHostId
        var ids = Set<String>()
        for (sourceHostId, detail) in sources {
            for ag in detail.archivedAgents {
                ids.insert(ag.agentId)
            }
            for ag in detail.agents where ag.archivedAtRfc3339 != nil
                || isSubagentArchived(kind: "managed", id: ag.agentId, hostId: selectedHid)
                || (sourceHostId != selectedHid && isSubagentArchived(kind: "managed", id: ag.agentId, hostId: sourceHostId)) {
                ids.insert(ag.agentId)
            }
        }
        return ids
    }

    public func hostIdForManagedChild(_ childAgentId: String) -> String? {
        activeManagedSubagentsWithHost.first(where: { $0.agent.agentId == childAgentId })?.hostId ?? selectedHostId
    }

    public var activeProviderSubagents: [FfiProviderSubagentDescriptor] {
        guard let aid = selectedAgentId, let detail = currentHostDetail else { return [] }
        return detail.providerSubagents[aid] ?? []
    }

    public func subagentArchiveKey(kind: String, id: String, hostId: String? = nil) -> String {
        let hid = hostId ?? selectedHostId ?? "local"
        return "\(hid)::\(kind)::\(id)"
    }

    public func isSubagentArchived(kind: String, id: String, hostId: String? = nil) -> Bool {
        archivedSubagentKeys.contains(subagentArchiveKey(kind: kind, id: id, hostId: hostId))
    }

    public func archiveManagedSubagent(
        _ childAgentId: String,
        childHostId explicitChildHostId: String? = nil,
        parentHostId explicitParentHostId: String? = nil
    ) {
        let cleanExplicitChild = explicitChildHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedChildHostId = (cleanExplicitChild?.isEmpty == false)
            ? cleanExplicitChild
            : hostIdForManagedChild(childAgentId)
        archiveSession(childAgentId, hostId: resolvedChildHostId)

        let cleanExplicitParent = explicitParentHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedParentHostId = (cleanExplicitParent?.isEmpty == false)
            ? cleanExplicitParent
            : selectedHostId
        archivedSubagentKeys.insert(
            subagentArchiveKey(kind: "managed", id: childAgentId, hostId: resolvedParentHostId)
        )
        if let resolvedChildHostId, !resolvedChildHostId.isEmpty {
            archivedSubagentKeys.insert(
                subagentArchiveKey(kind: "managed", id: childAgentId, hostId: resolvedChildHostId)
            )
        }
        UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
    }

    public func archiveNativeSubagent(_ subagentId: String) {
        let key = subagentArchiveKey(kind: "native", id: subagentId)
        archivedSubagentKeys.insert(key)
        UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
        hapticLight()
        showToast(OrbitL10n.tr("Archived subagent"))
    }

    public func archiveFinishedSubagents() {
        var count = 0
        let parentInFlight = isActiveAgentTurnBusy || activeAgent?.isSessionInFlight == true
        for entry in activeManagedSubagentsWithHost where !entry.agent.isSessionInFlight && !entry.agent.isAwaitingPermission {
            archiveManagedSubagent(
                entry.agent.agentId,
                childHostId: entry.hostId,
                parentHostId: selectedHostId
            )
            count += 1
        }
        for native in activeProviderSubagents where !(parentInFlight && native.status == .running) {
            let key = subagentArchiveKey(kind: "native", id: native.subagentId)
            if !archivedSubagentKeys.contains(key) {
                archivedSubagentKeys.insert(key)
                count += 1
            }
        }
        UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
        if count > 0 {
            hapticLight()
            showToast(OrbitL10n.fmt(
                count == 1 ? "Archived %d finished subagent" : "Archived %d finished subagents", count
            ))
        }
    }

    public var visibleManagedSubagents: [FfiAgentCard] {
        activeManagedSubagentsWithHost
            .filter {
                !isSubagentArchived(kind: "managed", id: $0.agent.agentId, hostId: selectedHostId)
                    && !isSubagentArchived(kind: "managed", id: $0.agent.agentId, hostId: $0.hostId)
            }
            .map(\.agent)
    }

    public var visibleProviderSubagents: [FfiProviderSubagentDescriptor] {
        activeProviderSubagents.filter { !isSubagentArchived(kind: "native", id: $0.subagentId) }
    }

    public var activeVisibleSubagentCount: Int {
        visibleManagedSubagents.count + visibleProviderSubagents.count
    }

    public var activeRunningBackgroundTaskCount: Int {
        (agentStage?.insights.backgroundTasks ?? []).filter { $0.status == .running }.count
    }

    /// Multi-host armed Orbit conditional timer count for `(hostId, agentId)`, preferring live
    /// `hostDetail.conditionalTimers` (Desktop `selectArmedTimerCountForAgent` parity) while honoring
    /// optimistic local cancellations on the selected host.
    public func armedConditionalTimerCount(forHostId hostId: String?, agentId: String?) -> Int {
        guard let aid = agentId, !aid.isEmpty else { return 0 }
        let resolvedDetail = detail(forHostId: hostId)
        let hostTimers = (resolvedDetail?.conditionalTimers ?? []).map {
            OrbitStageTimerRecord(id: $0.timerId, agentId: $0.agentId, isArmed: $0.state == .armed)
        }
        let isSameHost = (hostId ?? selectedHostId) == selectedHostId
        let localTimers: [OrbitStageTimerRecord] = isSameHost
            ? conditionalTimers.map {
                OrbitStageTimerRecord(id: $0.timerId, agentId: $0.agentId, isArmed: $0.state == .armed)
            }
            : []
        return OrbitStageActivityWaveLogic.reconcileArmedConditionalTimerCount(
            hostDetailTimers: hostTimers,
            localStoreTimers: localTimers,
            hasHostDetail: resolvedDetail != nil,
            agentId: aid
        )
    }

    /// Multi-host active unpaused goal predicate (`.running` or `.verifying`), mirroring Desktop
    /// `selectActiveGoalForAgent` without leaking `selectedHostId`'s `goalRuns` onto remote hosts.
    public func hasActiveUnpausedGoal(forHostId hostId: String?, agentId: String?) -> Bool {
        guard let aid = agentId, !aid.isEmpty else { return false }
        let detailGoals = detail(forHostId: hostId)?.goalRuns ?? []
        let isSameHost = (hostId ?? selectedHostId) == selectedHostId
        guard let goal = OrbitGoalShelfModel.selectSessionGoalRun(
            hostDetailGoals: detailGoals,
            storeGoals: isSameHost ? goalRuns : [],
            agentId: aid
        ) else {
            return false
        }
        return goal.status == .running || goal.status == .verifying
    }

    /// Collects recursive managed descendants (up to depth 8 across all loaded hosts), dispatched
    /// workspace peers referenced by `insightsSubagents`, provider-native subagents, and unconsumed
    /// insight entries, returning active running/awaiting counts aligned with Desktop `resolveSessionSubagents`.
    public func summarizeActiveSubagents(
        forHostId hostId: String?,
        agentId: String?,
        parentAgent: FfiAgentCard?,
        insightsSubagents: [FfiSessionSubagentEntry]
    ) -> OrbitStageActiveSubagentSummary {
        guard let hid = hostId, !hid.isEmpty, let aid = agentId, !aid.isEmpty else {
            return OrbitStageActiveSubagentSummary(runningCount: 0, awaitingCount: 0, firstActive: nil)
        }

        var sources: [(String, FfiHostDetail)] = []
        if let cur = currentHostDetail {
            sources.append((cur.host.hostId, cur))
        }
        for (childHostId, hostDetail) in hostDetailsByHostId where childHostId != currentHostDetail?.host.hostId {
            sources.append((childHostId, hostDetail))
        }

        var allByComposite: [String: (hostId: String, agent: FfiAgentCard)] = [:]
        var allById: [String: (hostId: String, agent: FfiAgentCard)] = [:]
        var childrenByParent: [String: [(hostId: String, agent: FfiAgentCard)]] = [:]

        for (sourceHostId, hostDetail) in sources {
            for ag in hostDetail.agents {
                let entry = (hostId: sourceHostId, agent: ag)
                allByComposite["\(sourceHostId)::\(ag.agentId)"] = entry
                if allById[ag.agentId] == nil {
                    allById[ag.agentId] = entry
                }
                if let pId = ag.parentAgentId, !pId.isEmpty {
                    let pHost = (ag.parentHostId?.isEmpty == false ? ag.parentHostId : nil) ?? sourceHostId
                    childrenByParent["\(pHost)::\(pId)", default: []].append(entry)
                }
            }
        }

        let maxDepth = OrbitStageActivityWaveLogic.maxSubagentLineageDepth
        var visited: Set<String> = ["\(hid)::\(aid)"]
        var queue: [(hostId: String, agent: FfiAgentCard, depth: Int)] = []
        var managedRecords: [OrbitStageManagedSubagentRecord] = []
        var archivedManagedIds = Set<String>()
        // Seed archived child IDs across loaded hosts so historical `insights.subagents` rows for
        // archived threads are never resurrected as `running` while a sibling child is active.
        for (sourceHostId, hostDetail) in sources {
            for ag in hostDetail.archivedAgents {
                archivedManagedIds.insert(ag.agentId)
            }
            for ag in hostDetail.agents where ag.archivedAtRfc3339 != nil
                || isSubagentArchived(kind: "managed", id: ag.agentId, hostId: hid)
                || (sourceHostId != hid && isSubagentArchived(kind: "managed", id: ag.agentId, hostId: sourceHostId)) {
                archivedManagedIds.insert(ag.agentId)
            }
        }
        for sa in insightsSubagents {
            if let childId = sa.childAgentId, !childId.isEmpty {
                let saHost = (sa.hostId?.isEmpty == false ? sa.hostId : nil) ?? hid
                if isSubagentArchived(kind: "managed", id: childId, hostId: hid)
                    || (saHost != hid && isSubagentArchived(kind: "managed", id: childId, hostId: saHost)) {
                    archivedManagedIds.insert(childId)
                }
            }
        }

        func isManagedTerminalFailedOrCanceled(_ agent: FfiAgentCard) -> Bool {
            guard !agent.isForegroundRunning, !agent.isAwaitingPermission else { return false }
            let lower = agent.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower.hasPrefix("error")
                || lower.hasPrefix("launch failed")
                || lower.hasPrefix("failed")
                || lower.hasPrefix("closed")
                || lower.hasPrefix("stopped")
                || lower.hasPrefix("interrupted")
                || lower.hasPrefix("canceled")
                || lower.hasPrefix("cancelled")
        }

        func enqueue(node: (hostId: String, agent: FfiAgentCard), depth: Int) {
            guard depth <= maxDepth else { return }
            let composite = "\(node.hostId)::\(node.agent.agentId)"
            guard visited.insert(composite).inserted else { return }

            let archived = node.agent.archivedAtRfc3339 != nil
                || isSubagentArchived(kind: "managed", id: node.agent.agentId, hostId: hid)
                || (node.hostId != hid && isSubagentArchived(kind: "managed", id: node.agent.agentId, hostId: node.hostId))
            if archived {
                archivedManagedIds.insert(node.agent.agentId)
            } else {
                let isAwaiting = node.agent.isAwaitingPermission
                let isRunning = !isAwaiting && !isManagedTerminalFailedOrCanceled(node.agent) && node.agent.isSessionInFlight
                let title = node.agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
                managedRecords.append(
                    OrbitStageManagedSubagentRecord(
                        hostId: node.hostId,
                        agentId: node.agent.agentId,
                        title: title.isEmpty ? node.agent.providerLabel : title,
                        depth: depth,
                        isArchived: false,
                        isAwaitingPermission: isAwaiting,
                        isRunning: isRunning,
                        fallbackPrompt: node.agent.taskSummary
                    )
                )
            }
            queue.append((hostId: node.hostId, agent: node.agent, depth: depth))
        }

        for child in childrenByParent["\(hid)::\(aid)"] ?? [] {
            enqueue(node: child, depth: 1)
        }

        // Workspace peers lack `parentAgentId`; Rust insight entries identify them.
        for sa in insightsSubagents {
            guard let childId = sa.childAgentId, childId.hasPrefix("ag_") else { continue }
            let node: (hostId: String, agent: FfiAgentCard)? = {
                if let saHost = sa.hostId, !saHost.isEmpty,
                   let exact = allByComposite["\(saHost)::\(childId)"] {
                    return exact
                }
                return allById[childId]
            }()
            guard let node else { continue }
            let insightDepth = sa.depth > 0 ? min(Int(sa.depth), maxDepth) : 1
            enqueue(node: node, depth: insightDepth)
        }

        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            guard current.depth < maxDepth else { continue }
            for child in childrenByParent["\(current.hostId)::\(current.agent.agentId)"] ?? [] {
                enqueue(node: child, depth: current.depth + 1)
            }
        }

        let providerList = detail(forHostId: hid)?.providerSubagents[aid] ?? []
        let providerRecords = providerList.map { ps in
            OrbitStageProviderSubagentRecord(
                subagentId: ps.subagentId,
                title: ps.title,
                subtitle: ps.subtitle,
                isArchived: isSubagentArchived(kind: "native", id: ps.subagentId, hostId: hid),
                isRunning: ps.status == .running
            )
        }

        let insightRecords = insightsSubagents.map { sa in
            OrbitStageInsightSubagentRecord(
                id: sa.id,
                role: sa.role,
                childAgentId: sa.childAgentId,
                providerSubagentId: sa.providerSubagentId,
                isRunning: sa.status == .running,
                isCompleted: sa.status == .completed,
                isFailed: sa.status == .failed || sa.status == .denied
            )
        }

        let resolvedParent = parentAgent ?? allByComposite["\(hid)::\(aid)"]?.agent
        let parentSettled: Bool = {
            guard let p = resolvedParent else { return false }
            return !p.isForegroundRunning && !p.hasRunningSubagents && !p.isAwaitingPermission
        }()

        return OrbitStageActivityWaveLogic.summarizeActiveSubagents(
            managed: managedRecords,
            archivedManagedIds: archivedManagedIds,
            provider: providerRecords,
            insights: insightRecords,
            parentSettled: parentSettled
        )
    }

    /// Computes the Desktop-parity bottom-of-stream activity wave summary for either the main Stage
    /// or a scoped child conversation (`SubagentInspectorSheet`).
    public func stageActivityWaveState(
        forHostId hostId: String?,
        agentId: String?,
        parentAgent: FfiAgentCard?,
        insights: FfiSessionInsights?,
        isForegroundRunning: Bool
    ) -> (summary: OrbitStageActivitySummary, firstActiveSubagent: OrbitStageActiveSubagentTarget?)? {
        guard let hid = hostId, !hid.isEmpty, let aid = agentId, !aid.isEmpty else {
            return nil
        }
        // Allocation-free hot-path during active foreground streaming: non-blocking background items
        // are suppressed while streaming, and only non-archived managed descendants can await permission.
        if isForegroundRunning {
            let anyAwaiting = (currentHostDetail?.agents.contains { $0.isAwaitingPermission && $0.archivedAtRfc3339 == nil } == true)
                || hostDetailsByHostId.values.contains { detail in
                    detail.agents.contains { $0.isAwaitingPermission && $0.archivedAtRfc3339 == nil }
                }
            if !anyAwaiting {
                return nil
            }
        }
        let subagents = summarizeActiveSubagents(
            forHostId: hid,
            agentId: aid,
            parentAgent: parentAgent,
            insightsSubagents: insights?.subagents ?? []
        )
        if isForegroundRunning {
            let input = OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: subagents.awaitingCount,
                runningBackgroundTasks: [],
                armedTimersCount: 0,
                hasActiveGoal: false,
                isForegroundRunning: true
            )
            guard let summary = OrbitStageActivityWaveLogic.summarize(input) else {
                return nil
            }
            return (summary: summary, firstActiveSubagent: subagents.firstActive)
        }
        let runningTasks: [OrbitStageActivityBackgroundTask] = (insights?.backgroundTasks ?? []).compactMap { task in
            guard task.status == .running else { return nil }
            let mappedKind: OrbitStageActivityBackgroundTaskKind = {
                switch task.kind {
                case .shell: return .shell
                case .queued: return .queued
                case .wakeup: return OrbitStageActivityWaveLogic.mapFfiWakeupTaskKind(id: task.id)
                }
            }()
            return OrbitStageActivityBackgroundTask(
                id: task.id,
                kind: mappedKind,
                title: task.title,
                command: task.command
            )
        }
        let input = OrbitStageActivityInput(
            runningSubagentsCount: subagents.runningCount,
            awaitingSubagentsCount: subagents.awaitingCount,
            runningBackgroundTasks: runningTasks,
            armedTimersCount: armedConditionalTimerCount(forHostId: hid, agentId: aid),
            hasActiveGoal: hasActiveUnpausedGoal(forHostId: hid, agentId: aid),
            isForegroundRunning: isForegroundRunning
        )
        guard let summary = OrbitStageActivityWaveLogic.summarize(input) else {
            return nil
        }
        return (summary: summary, firstActiveSubagent: subagents.firstActive)
    }

    public func openProviderSubagentTimeline(parentAgentId: String, subagentId: String, hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty, let core else { return }
        openProviderTimelineByHost[hid] = ProviderTimelineKey(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
        coreWriteQueue.async { [weak self] in
            core.openProviderSubagentTimeline(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core, self.openProviderTimelineByHost[hid]?.subagentId == subagentId,
                      self.openProviderTimelineByHost[hid]?.parentAgentId == parentAgentId else { return }
                self.scheduleProviderSubagentEventsRefresh(parentAgentId: parentAgentId, subagentId: subagentId, hostId: hid)
            }
        }
    }

    public func providerSubagentEvents(
        parentAgentId: String, subagentId: String, hostId: String? = nil
    ) -> [FfiProviderSubagentEvent] {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty else { return [] }
        let key = ProviderTimelineKey(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
        return subagentTimelinesCache[key.storageKey] ?? []
    }

    func touchProviderTimeline(_ key: ProviderTimelineKey) {
        providerTimelineRecency.removeAll { $0 == key }
        providerTimelineRecency.append(key)
    }

    public func scheduleProviderSubagentEventsRefresh(
        parentAgentId: String, subagentId: String, hostId: String? = nil
    ) {
        guard let core, let hid = hostId ?? selectedHostId, !hid.isEmpty else { return }
        let key = ProviderTimelineKey(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
        guard providerTimelineTasks[key] == nil else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - (providerTimelineReadAt[key] ?? -.infinity)
        let delay = max(0, 0.20 - elapsed)
        providerTimelineTasks[key] = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: OrbitNumericSafety.clampedNanoseconds(fromSeconds: delay)) } catch { return }
            }
            guard let self else { return }
            let events = await self.runOnCoreRpcQueue {
                core.providerSubagentTimeline(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
            }
            guard !Task.isCancelled else { return }
            self.providerTimelineTasks.removeValue(forKey: key)
            guard self.core === core else { return }
            self.providerTimelineReadAt[key] = ProcessInfo.processInfo.systemUptime
            self.touchProviderTimeline(key)
            var cache = self.subagentTimelinesCache
            if events.isEmpty { cache.removeValue(forKey: key.storageKey) }
            else { cache[key.storageKey] = events }
            if self.providerTimelineRecency.count > 24 {
                let old = self.providerTimelineRecency.removeFirst()
                self.providerTimelineReadAt.removeValue(forKey: old)
                cache.removeValue(forKey: old.storageKey)
            }
            if self.subagentTimelinesCache != cache { self.subagentTimelinesCache = cache }
            if self.dirtyProviderTimelines.remove(key) != nil {
                self.scheduleProviderSubagentEventsRefresh(
                    parentAgentId: parentAgentId, subagentId: subagentId, hostId: hid
                )
            }
        }
    }

    public func loadScopedAgentStage(
        hostId: String,
        agentId: String,
        subscribe: Bool
    ) async -> FfiAgentStage? {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty, let core else { return nil }
        return await Task.detached(priority: .userInitiated) {
            if subscribe {
                core.openAgentTimeline(hostId: cleanHost, agentId: cleanAgent)
            }
            return core.agentStage(hostId: cleanHost, agentId: cleanAgent)
        }.value
    }

    public func loadScopedProviderSubagentTurns(
        hostId: String,
        parentAgentId: String,
        subagentId: String,
        fallbackPrompt: String? = nil,
        subscribe: Bool
    ) async -> [FfiStageTurn] {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanParent = parentAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSub = subagentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanParent.isEmpty, !cleanSub.isEmpty, let core else { return [] }
        let normalizedPrompt = fallbackPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptArg = (normalizedPrompt?.isEmpty == false) ? normalizedPrompt : nil
        return await Task.detached(priority: .userInitiated) {
            if subscribe {
                core.openProviderSubagentTimeline(
                    hostId: cleanHost,
                    parentAgentId: cleanParent,
                    subagentId: cleanSub
                )
            }
            return core.providerSubagentTurns(
                hostId: cleanHost,
                parentAgentId: cleanParent,
                subagentId: cleanSub,
                fallbackPrompt: promptArg
            )
        }.value
    }

    // MARK: - Inspector & Sheet Openers (iPad 3rd Column + iPhone Sheets)

    public func openWorkspaceBoard(workspaceId: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        fetchWorkspaceBoardAndEvents(workspaceId, hostId: resolvedHost)
        hapticLight()
        if canShowInlineDiffInspector && resolvedHost == selectedHostId && activeWorkspace?.workspaceId == workspaceId {
            padInspectorTab = .board
            syncSidePanelScopeOpenTab(.board, targetId: workspaceId)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.workspaceBoard(workspaceId: workspaceId, hostId: resolvedHost))
        }
    }

    public func openSessionOverview(focusSection: OrbitStageActivityPrimarySection? = nil) {
        hapticLight()
        overviewFocusSection = focusSection
        if let aid = selectedAgentId, let hid = selectedHostId, let core {
            coreReadQueue.async {
                core.listProviderSubagents(hostId: hid, parentAgentId: aid)
            }
        }
        if canShowInlineDiffInspector {
            padInspectorTab = .overview
            syncSidePanelScopeOpenTab(.overview)
            withAnimation(.easeOut(duration: 0.2)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.sessionOverview)
        }
    }

    public func openWorkspaceFiles(
        initialPath: String? = nil,
        line: Int? = nil,
        endLine: Int? = nil,
        hostId: String? = nil,
        rootCwd: String? = nil,
        forceFileViewer: Bool = false
    ) {
        let trimmedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRoot = rootCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !forceFileViewer,
           line == nil,
           let p = initialPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !p.isEmpty,
           let mediaKind = OrbitNativeMediaKind.infer(fromPath: p) {
            let effectiveHost = (trimmedHost?.isEmpty == false ? trimmedHost : nil) ?? selectedHostId ?? ""
            let effectiveRoot = (trimmedRoot?.isEmpty == false ? trimmedRoot : nil) ?? activeCwd
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(p, rootCwd: effectiveRoot)
            if mediaKind == .image {
                hapticLight()
                let item = OrbitPromptImageGalleryItem(
                    index: 0,
                    path: resolved,
                    label: OrbitPathLogic.basename(resolved),
                    hostId: effectiveHost,
                    cwd: effectiveRoot
                )
                presentedDirectImageGallery = PromptImageGalleryPresentation(items: [item], initialIndex: 0)
                return
            } else if let rawStreamUrl = OrbitPromptImageCache.shared.resolvedMediaUrl(
                hostId: effectiveHost,
                cwd: effectiveRoot,
                path: resolved
            ) {
                let streamUrl = mediaKind == .video
                    ? OrbitPromptImageCache.loopbackMediaVariantUrl(
                        rawStreamUrl,
                        queryItems: [URLQueryItem(name: "stream", value: "preview")]
                    )
                    : rawStreamUrl
                hapticLight()
                presentedNativeMedia = OrbitNativeMediaPresentation(
                    kind: mediaKind,
                    hostId: effectiveHost,
                    cwd: effectiveRoot,
                    path: resolved,
                    title: OrbitPathLogic.basename(resolved),
                    streamUrl: streamUrl
                )
                return
            }
        }
        let previousHost = selectedHostId
        let previousCwd = OrbitPathLogic.normalizePath(activeCwd)
        if let targetHost = trimmedHost, !targetHost.isEmpty, targetHost != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(
                targetHost,
                targetCwd: (trimmedRoot?.isEmpty == false) ? trimmedRoot : nil
            )
        }
        if let root = trimmedRoot, !root.isEmpty {
            updateActiveWorkspaceCwd(root)
        }
        let scopeChanged = selectedHostId != previousHost || OrbitPathLogic.normalizePath(activeCwd) != previousCwd
        let openExplorer = initialPath == nil && (scopeChanged || rootCwd != nil)
        if openExplorer {
            activeWorkspaceFilePath = nil
            activeWorkspaceFileLine = nil
            activeWorkspaceFileEndLine = nil
        } else {
            activeWorkspaceFileLine = line
            activeWorkspaceFileEndLine = endLine ?? line
        }
        refreshWorkspaceFiles()
        workspaceFileOpenNonce &+= 1
        if let p = initialPath, !p.isEmpty {
            let effectiveRoot = trimmedRoot.flatMap { $0.isEmpty ? nil : $0 } ?? activeCwd
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(p, rootCwd: effectiveRoot)
            activeWorkspaceFilePath = resolved
            loadWorkspaceFile(path: resolved, forceRefresh: true)
        }
        hapticLight()
        if canShowInlineDiffInspector {
            padInspectorTab = .files
            syncSidePanelScopeOpenTab(.files, targetId: activeWorkspaceFilePath)
            withAnimation(.easeOut(duration: 0.2)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.workspaceFiles(
                initialPath: openExplorer ? nil : activeWorkspaceFilePath,
                hostId: selectedHostId, rootCwd: activeCwd
            ))
        }
    }

    public func setGitReviewScope(_ scope: OrbitGitReviewScope) {
        gitReviewScope = scope
        let nextStaged = (scope == .staged)
        if gitStagedMode != nextStaged {
            gitStagedMode = nextStaged
        }
        refreshGitReview()
        hapticLight()
    }

    func reassertSheetScope(hostId: String?, rootCwd: String?) {
        if let hostId, !hostId.isEmpty, selectedHostId != hostId {
            switchSelectedHostAtomicallyForNavigation(hostId, targetCwd: rootCwd)
        }
        if let rootCwd, !rootCwd.isEmpty, !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, rootCwd) {
            updateActiveWorkspaceCwd(rootCwd)
        }
    }

    public func presentSheetSafely(_ destination: OrbitSheetDestination) {
        let next = OrbitModalQueueLogic.enqueue(
            destination, into: pendingSheetDestinations, currentlyPresented: nil, isDismissing: false
        )
        if next.count != pendingSheetDestinations.count { pendingSheetDestinations = next }
    }

    func takePendingSheetDestinations() -> [OrbitSheetDestination] {
        let destinations = pendingSheetDestinations
        if !destinations.isEmpty { pendingSheetDestinations = [] }
        return destinations
    }

    public func openSideQuestion(prefillAndSubmit question: String? = nil) {
        hapticLight()
        if canShowInlineDiffInspector {
            padInspectorTab = .sideQuestion
            syncSidePanelScopeOpenTab(.sideQuestion)
            withAnimation(.easeOut(duration: 0.2)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.sideQuestion)
        }
        if let q = question?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            submitSideQuestion(q)
        }
    }

    // MARK: - Workspace File Viewer & Quote

    public func loadWorkspaceFile(path: String, forceRefresh: Bool = false) {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let cwd = activeCwd
        let cacheKey = "\(hid)::\(cwd)::\(path)"
        activeWorkspaceFilePath = path
        if !forceRefresh, workspaceFileCache[cacheKey] != nil {
            workspaceFileLoadingPath = nil
            workspaceFileError = nil
            return
        }
        workspaceFileLoadEpoch &+= 1
        let capturedLoadEpoch = workspaceFileLoadEpoch
        let capturedHostEpoch = hostSelectionEpoch
        workspaceFileLoadingPath = path
        workspaceFileError = nil
        Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                let file: FfiWorkspaceFile = try await self.runOnCoreRpcQueue {
                    try coreRef.readWorkspaceFile(hostId: hid, cwd: cwd, path: path)
                }
                guard self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else {
                    return
                }
                if self.workspaceFileCache.count >= 30,
                   !self.workspaceFileCacheOrder.isEmpty {
                    let evicted = self.workspaceFileCacheOrder.removeFirst()
                    if evicted != cacheKey {
                        self.workspaceFileCache.removeValue(forKey: evicted)
                    }
                }
                self.workspaceFileCacheOrder.removeAll(where: { $0 == cacheKey })
                self.workspaceFileCacheOrder.append(cacheKey)
                self.workspaceFileCache[cacheKey] = file
                guard self.hostSelectionEpoch == capturedHostEpoch,
                      self.workspaceFileLoadEpoch == capturedLoadEpoch,
                      self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd),
                      self.activeWorkspaceFilePath == path else {
                    return
                }
                if self.workspaceFileLoadingPath == path {
                    self.workspaceFileLoadingPath = nil
                }
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.hostSelectionEpoch == capturedHostEpoch,
                      self.workspaceFileLoadEpoch == capturedLoadEpoch,
                      self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd),
                      self.activeWorkspaceFilePath == path else {
                    return
                }
                if self.workspaceFileLoadingPath == path {
                    self.workspaceFileLoadingPath = nil
                }
                if case let FfiOrbitError.Core(detail) = error {
                    self.workspaceFileError = detail
                } else {
                    self.workspaceFileError = OrbitErrorFormatter.humanize(error)
                }
            }
        }
    }

    public func cachedWorkspaceFile(path: String) -> FfiWorkspaceFile? {
        guard let hid = selectedHostId else { return nil }
        return workspaceFileCache["\(hid)::\(activeCwd)::\(path)"]
    }

    public func quoteFileLine(path: String, lineNumber: UInt32, content: String) {
        let snippetId = "\(path):\(lineNumber):\(content.hashValue)"
        guard !quotedDiffSnippets.contains(where: { $0.id == snippetId }) else {
            showToast(OrbitL10n.tr("Line already quoted"))
            return
        }
        let snippet = QuotedDiffSnippet(
            id: snippetId,
            path: path,
            lineNumber: lineNumber,
            kind: .context,
            content: content
        )
        quotedDiffSnippets.append(snippet)
        hapticLight()
        showToast(OrbitL10n.fmt("Quoted %@", snippet.chipLabel))
    }

    public func attachWorkspaceFileToComposer(_ path: String) {
        let item = ComposerContextItem.file(path: path)
        if !attachedContexts.contains(item) {
            attachedContexts.append(item)
        }
        hapticLight()
        showToast(OrbitL10n.fmt("Attached @%@", OrbitFormatters.shortPath(path)))
    }

    // MARK: - Checkpoint Rewind

    public func rewindAgent(
        toBeforeSeq seq: UInt64,
        restoreFiles: Bool,
        hostId: String? = nil,
        agentId: String? = nil
    ) {
        let explicitHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitAgent = agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = (explicitHost?.isEmpty == false ? explicitHost : selectedHostId),
              let aid = (explicitAgent?.isEmpty == false ? explicitAgent : selectedAgentId),
              let coreRef = core,
              let requestScope = captureHostScope(hostId: hid) else {
            return
        }
        let targetedActiveSession = (hid == selectedHostId && aid == selectedAgentId)
        let capturedSelectionGen = stageSelectionGeneration
        hapticMedium()
        showToast(restoreFiles ? OrbitL10n.tr("Rewinding conversation & files…") : OrbitL10n.tr("Rewinding conversation…"))
        Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                let result: FfiRewindAgentResult = try await self.runOnCoreRpcQueue {
                    try coreRef.rewindAgent(
                        hostId: hid,
                        agentId: aid,
                        toBeforeSeq: seq,
                        restoreFiles: restoreFiles
                    )
                }
                guard self.core === coreRef else { return }
                if self.hosts.contains(where: { $0.hostId == hid }) {
                    self.reloadHostDetail(hid)
                }
                guard self.isScopeCurrent(requestScope) else { return }
                let isStillActiveSession = self.selectedHostId == hid
                    && self.selectedAgentId == aid
                    && (!targetedActiveSession || self.stageSelectionGeneration == capturedSelectionGen)
                if isStillActiveSession {
                    if let prompt = result.restoredPrompt, !prompt.isEmpty, self.composerText.isEmpty {
                        self.composerText = prompt
                    }
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                    self.refreshGitReview()
                }
                self.hapticSuccess()
                let msg = result.restoredFiles > 0
                    ? "Rewound (\(result.restoredFiles) files restored)"
                    : (result.notice ?? "Rewound conversation")
                self.showToast(msg)
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.isScopeCurrent(requestScope) else {
                    return
                }
                let isStillActiveSession = self.selectedHostId == hid
                    && self.selectedAgentId == aid
                    && (!targetedActiveSession || self.stageSelectionGeneration == capturedSelectionGen)
                guard !targetedActiveSession || isStillActiveSession else { return }
                if case let FfiOrbitError.Core(detail) = error {
                    self.lastError = detail
                } else {
                    self.lastError = OrbitErrorFormatter.humanize(error)
                }
                self.hapticWarning()
            }
        }
    }

    // MARK: - Side Question (/btw) Streaming

    public var activeSideQuestionScopeKey: String {
        let hid = selectedHostId ?? "none"
        let scope = selectedAgentId ?? "draft::\(activeCwd)"
        return "\(hid)::\(scope)"
    }

    public var activeSideQuestions: [SideQuestionEntry] {
        sideQuestionsByScope[activeSideQuestionScopeKey] ?? []
    }

    public func sideQuestionDraft(for scopeKey: String) -> String {
        sideQuestionDraftsByScope[scopeKey] ?? ""
    }

    public func setSideQuestionDraft(_ text: String, for scopeKey: String) {
        sideQuestionDraftsByScope[scopeKey] = text
    }

    public func submitSideQuestion(_ rawQuestion: String) {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        let entry = SideQuestionEntry(question: question, isStreaming: true)
        var list = sideQuestionsByScope[scopeKey] ?? []
        list.append(entry)
        sideQuestionsByScope[scopeKey] = list
        sideQuestionDraftsByScope[scopeKey] = ""

        let listener = WeakSideQuestionListenerBridge(owner: self, scopeKey: scopeKey, entryId: entry.id)
        activeSideQuestionListeners[entry.id] = listener

        let req = FfiAskSideQuestionRequest(
            hostId: hid,
            agentId: selectedAgentId,
            cwd: activeCwd,
            provider: selectedProvider,
            acpAgentId: activeAgent?.acpAgentId,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: activeAgent?.fastMode ?? fastModeEnabled,
            question: question,
            contextSummary: "",
            forceFreshFork: false,
            entryId: entry.id
        )
        hapticLight()

        Task { @MainActor [weak self] in
            do {
                let reqId: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try coreRef.askSideQuestion(req: req, listener: listener)
                }
                guard let self,
                      self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                if self.cancelledSideQuestionEntryIds.remove(entry.id) != nil {
                    if !reqId.isEmpty {
                        Task {
                            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                                _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
                            }
                        }
                    }
                    return
                }
                if var items = self.sideQuestionsByScope[scopeKey],
                   let idx = items.firstIndex(where: { $0.id == entry.id }) {
                    items[idx].requestId = reqId
                    if items[idx].isStreaming { self.activeSideQuestionRequestIds.insert(reqId) }
                    self.sideQuestionsByScope[scopeKey] = items
                }
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                let detail: String
                if case let FfiOrbitError.Core(msg) = error {
                    detail = msg
                } else {
                    detail = OrbitErrorFormatter.humanize(error)
                }
                if var items = self.sideQuestionsByScope[scopeKey],
                   let idx = items.firstIndex(where: { $0.id == entry.id }) {
                    items[idx].isStreaming = false
                    items[idx].error = detail
                    self.sideQuestionsByScope[scopeKey] = items
                }
                self.activeSideQuestionListeners.removeValue(forKey: entry.id)
            }
        }
    }

    nonisolated static func wireProviderSlug(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity: return "antigravity"
        case .codex: return "codex"
        case .claudeCode: return "claude_code"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .acp: return "acp"
        }
    }

    nonisolated static func wireEffortSlug(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off: return "off"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh: return "xhigh"
        case .max: return "max"
        case .ultra: return "ultra"
        }
    }

    nonisolated static func providerKindFromWireSlug(_ raw: String) -> FfiProviderKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return .antigravity
        case "codex": return .codex
        case "claude_code", "claude-code", "claude": return .claudeCode
        case "opencode", "open_code": return .openCode
        case "gemini_cli", "gemini-cli", "gemini": return .geminiCli
        case "cursor_agent", "cursor-agent", "cursor": return .cursorAgent
        case "copilot": return .copilot
        case "goose": return .goose
        case "pi": return .pi
        case "kimi": return .kimi
        case "cline": return .cline
        case "mistral_vibe", "mistral-vibe": return .mistralVibe
        case "augment": return .augment
        case "acp": return .acp
        default: return nil
        }
    }

    nonisolated static func reasoningEffortFromWireSlug(_ raw: String?) -> FfiReasoningEffort? {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !clean.isEmpty else {
            return nil
        }
        switch clean {
        case "off": return .off
        case "low": return .low
        case "medium": return .medium
        case "high": return .high
        case "xhigh", "extra_high": return .xhigh
        case "max": return .max
        case "ultra": return .ultra
        default: return nil
        }
    }

    public func hydrateAndWarmSideQuestion() {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        let hydrationToken = UUID()
        sideQuestionHydrationTokens[scopeKey] = hydrationToken
        let aid = selectedAgentId
        let cwd = activeCwd
        let providerSlug = Self.wireProviderSlug(selectedProvider)
        let acpAgentId = activeAgent?.acpAgentId
        let model = selectedModel
        let effortSlug = selectedEffort.map(Self.wireEffortSlug)
        let fastMode = activeAgent?.fastMode ?? fastModeEnabled

        Task { @MainActor [weak self] in
            let entries: [SideQuestionEntry]? = await Task.detached(priority: .utility) {
                guard let raw = try? coreRef.getSideQuestionThreadJson(hostId: hid, agentId: aid, cwd: cwd),
                      let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawEntries = obj["entries"] as? [[String: Any]] else { return nil }
                var parsed: [SideQuestionEntry] = []
                for item in rawEntries {
                    guard let entryId = item["entry_id"] as? String,
                          let question = item["question"] as? String else { continue }
                    let answer = item["answer"] as? String ?? ""
                    let status = item["status"] as? String ?? "done"
                    let err = item["error"] as? String
                    let strat = item["strategy"] as? String
                    let createdMs = (item["created_at_ms"] as? NSNumber)?.doubleValue ?? 0
                    let createdAt = createdMs > 0 ? Date(timeIntervalSince1970: createdMs / 1000.0) : Date()
                    var steps: [SideQuestionStepItem] = []
                    if let rawSteps = item["steps"] as? [[String: Any]] {
                        for st in rawSteps {
                            if let sid = st["step_id"] as? String, let lbl = st["label"] as? String {
                                steps.append(SideQuestionStepItem(
                                    id: sid,
                                    label: lbl,
                                    status: st["status"] as? String ?? "completed"
                                ))
                            }
                        }
                    }
                    var blocks: [String] = []
                    if let rawBlocks = item["write_blocks"] as? [[String: Any]] {
                        for wb in rawBlocks {
                            if let tn = wb["tool_name"] as? String, let r = wb["reason"] as? String {
                                blocks.append("\(tn): \(r)")
                            }
                        }
                    }
                    parsed.append(SideQuestionEntry(
                        id: entryId,
                        requestId: "",
                        question: question,
                        answer: answer,
                        error: err,
                        isStreaming: status == "streaming",
                        isCancelled: status == "cancelled",
                        steps: steps,
                        writeBlocks: blocks,
                        strategy: strat,
                        createdAt: createdAt,
                        blocks: (item["blocks"] as? [[String: Any]])?.compactMap(OrbitSideQuestionPayload.decodeBlock)
                    ))
                }
                return parsed
            }.value
            guard let self, self.core === coreRef,
                  self.sideQuestionHydrationTokens[scopeKey] == hydrationToken else { return }
            self.sideQuestionHydrationTokens.removeValue(forKey: scopeKey)
            if let parsed = entries {
                let local = self.sideQuestionsByScope[scopeKey] ?? []
                let localById = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let parsedIds = Set(parsed.map(\.id))
                let merged = parsed.map { entry in
                    if let current = localById[entry.id], current.isStreaming || current.createdAt > entry.createdAt {
                        return current
                    }
                    return entry
                } + local.filter { !parsedIds.contains($0.id) }
                if local != merged { self.sideQuestionsByScope[scopeKey] = merged }
            }

            var warmBody: [String: Any] = [
                "host_id": hid,
                "cwd": cwd,
                "provider": providerSlug,
                "fast_mode": fastMode,
            ]
            if let aid { warmBody["agent_id"] = aid }
            if let acpAgentId { warmBody["acp_agent_id"] = acpAgentId }
            if let model { warmBody["model"] = model }
            if let effortSlug { warmBody["effort"] = effortSlug }
            if let payload = try? JSONSerialization.data(withJSONObject: warmBody),
               let json = String(data: payload, encoding: .utf8) {
                _ = try? await Task.detached(priority: .utility) {
                    try coreRef.warmSideSessionJson(reqJson: json)
                }.value
            }
        }
    }

    public func cancelSideQuestion() {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        guard var items = sideQuestionsByScope[scopeKey] else { return }
        var toCancel: [String] = []
        for idx in items.indices where items[idx].isStreaming {
            items[idx].isStreaming = false
            items[idx].isCancelled = true
            let reqId = items[idx].requestId
            if !reqId.isEmpty {
                toCancel.append(reqId)
                activeSideQuestionRequestIds.remove(reqId)
            } else {
                cancelledSideQuestionEntryIds.insert(items[idx].id)
            }
            activeSideQuestionListeners.removeValue(forKey: items[idx].id)
        }
        sideQuestionsByScope[scopeKey] = items
        hapticLight()
        for reqId in toCancel {
            Task.detached(priority: .userInitiated) {
                _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
            }
        }
    }

    public func promoteSideQuestionToSession(worktree: Bool = false) {
        guard !isPromotingSideQuestion, let hid = selectedHostId, let coreRef = core else { return }
        isPromotingSideQuestion = true
        let aid = selectedAgentId
        let cwd = activeCwd
        var payload: [String: Any] = [
            "host_id": hid,
            "cwd": cwd,
            "target": worktree ? ["kind": "new_worktree"] : ["kind": "same_directory"],
        ]
        if let aid { payload["agent_id"] = aid }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            isPromotingSideQuestion = false
            return
        }
        let hostEpoch = hostSelectionEpoch
        hapticMedium()
        Task { @MainActor [weak self] in
            defer { self?.isPromotingSideQuestion = false }
            do {
                let resultJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try coreRef.promoteSideQuestionToSessionJson(reqJson: json)
                }
                guard let self,
                      self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                if let rData = resultJson.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: rData) as? [String: Any],
                   let agentObj = obj["agent"] as? [String: Any],
                   let newAgentId = agentObj["agent_id"] as? String {
                    self.reloadHostDetail(hid)
                    if self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch {
                        self.activeSheet = nil
                        self.selectAgent(hostId: hid, agentId: newAgentId)
                    }
                    self.showToast(worktree ? OrbitL10n.tr("Promoted in new Git worktree") : OrbitL10n.tr("Promoted to session"))
                }
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.showToast(OrbitErrorFormatter.humanize(error), isWarning: true)
            }
        }
    }

    public func sideQuestions(hostId: String, agentId: String) -> [SideQuestionEntry] {
        sideQuestionState.sideQuestions(hostId: hostId, agentId: agentId)
    }

    func handleSideQuestionEvent(scopeKey: String, entryId: String, event: OrbitSideQuestionPayload) {
        if case let .delta(requestId, text) = event {
            sideQuestionState.appendDelta(scope: scopeKey, entryId: entryId, requestId: requestId, text: text)
            return
        }
        guard var items = sideQuestionsByScope[scopeKey],
              let idx = items.firstIndex(where: { $0.id == entryId }) else { return }
        let previous = items[idx]
        switch event {
        case .delta:
            return
        case let .rich(requestId, content):
            guard previous.isStreaming, !previous.isCancelled,
                  previous.requestId.isEmpty || previous.requestId == requestId else { return }
            switch content {
            case let .strategy(strategy): items[idx].strategy = strategy
            case let .step(step):
                if let existing = items[idx].steps.firstIndex(where: { $0.id == step.id }) {
                    items[idx].steps[existing] = step
                } else {
                    items[idx].steps.append(step)
                }
            case let .writeBlocked(text):
                if !items[idx].writeBlocks.contains(text) { items[idx].writeBlocks.append(text) }
            case let .blocks(blocks): items[idx].blocks = blocks
            case .ignored: return
            }
        case let .done(requestId, fullText, error, cancelled, blocks):
            guard previous.requestId.isEmpty || previous.requestId == requestId else { return }
            if !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items[idx].answer = fullText
                items[idx].blocks = blocks
            }
            items[idx].isCancelled = cancelled || previous.isCancelled
            items[idx].error = items[idx].isCancelled ? nil : error
            items[idx].isStreaming = false
            cancelledSideQuestionEntryIds.remove(entryId)
            activeSideQuestionListeners.removeValue(forKey: entryId)
            activeSideQuestionRequestIds.remove(requestId)
        }
        if items[idx] != previous { sideQuestionsByScope[scopeKey] = items }
    }

    public func clearSideQuestions() {
        let key = activeSideQuestionScopeKey
        let hid = selectedHostId
        let aid = selectedAgentId
        let cwd = activeCwd
        let coreRef = core
        sideQuestionHydrationTokens.removeValue(forKey: key)
        if let existing = sideQuestionsByScope.removeValue(forKey: key) {
            for entry in existing {
                activeSideQuestionListeners.removeValue(forKey: entry.id)
                if !entry.requestId.isEmpty {
                    activeSideQuestionRequestIds.remove(entry.requestId)
                    if let hid, let coreRef, entry.isStreaming {
                        let reqId = entry.requestId
                        Task.detached(priority: .utility) {
                            _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
                        }
                    }
                }
            }
        }
        if let hid, let coreRef {
            Task.detached(priority: .utility) {
                _ = try? coreRef.resetSideQuestionThread(hostId: hid, agentId: aid, cwd: cwd, clearHistory: true)
            }
        }
        hapticLight()
    }

    public func promoteSideQuestionToComposer(_ entry: SideQuestionEntry) {
        let excerpt = entry.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = entry.question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !excerpt.isEmpty {
            quoteAssistantReply(turnKey: "btw-\(entry.id)", text: "Q: \(prefix)\n\n\(excerpt)")
        } else if !prefix.isEmpty {
            composerText = composerText.isEmpty ? prefix : "\(composerText)\n\(prefix)"
        }
        activeSheet = nil
        requestComposerFocus()
    }

}
