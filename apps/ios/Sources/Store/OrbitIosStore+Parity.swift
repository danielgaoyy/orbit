import Foundation
import SwiftUI

// MARK: - 5.0 Parity Store Methods (Personal Agent, Global Decisions, Approvals, Search, Router & Mesh)

extension OrbitIosStore {

    // MARK: - Navigation, Personal Agent Resolution & Global Overview

    /// Synchronous in-memory canonical Personal Agent lookup matching `orbit-client-core` and
    /// Desktop (`selectPersonalAgentRef`): checks hydrated host details, cached briefing, and
    /// discovered router candidates with zero RPC delay.
    public var resolvedPersonalAgentRef: OrbitPersonalAgentCandidate? {
        let primaryHostId = syncedPrimaryRouterSelection?.hostId
            ?? primaryRouterCandidate?.hostId
        let onlineHostIds = Set(hosts.compactMap { host -> String? in
            switch host.connectionState {
            case .onlineDirect, .onlineRelay:
                return host.hostId
            case .connectingDirect, .connectingRelay, .disconnected:
                return nil
            }
        })

        var candidatesByKey: [String: OrbitPersonalAgentCandidate] = [:]

        for (hid, detail) in hostDetailsByHostId {
            for agent in detail.agents where agent.isPersonalRouter && agent.archivedAtRfc3339 == nil {
                let key = "\(hid)::\(agent.agentId)"
                candidatesByKey[key] = OrbitPersonalAgentCandidate(
                    hostId: hid,
                    agentId: agent.agentId,
                    isPrimaryRouterHost: hid == primaryHostId,
                    isHostOnline: onlineHostIds.contains(hid),
                    updatedAtRfc3339: agent.updatedAtRfc3339
                )
            }
        }

        if let cur = selectedHostDetail {
            let hid = cur.host.hostId
            for agent in cur.agents where agent.isPersonalRouter && agent.archivedAtRfc3339 == nil {
                let key = "\(hid)::\(agent.agentId)"
                if candidatesByKey[key] == nil {
                    candidatesByKey[key] = OrbitPersonalAgentCandidate(
                        hostId: hid,
                        agentId: agent.agentId,
                        isPrimaryRouterHost: hid == primaryHostId,
                        isHostOnline: onlineHostIds.contains(hid),
                        updatedAtRfc3339: agent.updatedAtRfc3339
                    )
                }
            }
        }

        for candidate in routerHostCandidates where candidate.routerEnabled {
            guard let aid = candidate.activeRouterAgentId, !aid.isEmpty else { continue }
            let key = "\(candidate.hostId)::\(aid)"
            if candidatesByKey[key] == nil {
                candidatesByKey[key] = OrbitPersonalAgentCandidate(
                    hostId: candidate.hostId,
                    agentId: aid,
                    isPrimaryRouterHost: candidate.hostId == primaryHostId,
                    isHostOnline: candidate.online || onlineHostIds.contains(candidate.hostId),
                    updatedAtRfc3339: ""
                )
            }
        }

        if let ref = personalAgentBriefing?.personalAgent, !ref.agentId.isEmpty {
            let key = "\(ref.hostId)::\(ref.agentId)"
            if candidatesByKey[key] == nil {
                candidatesByKey[key] = OrbitPersonalAgentCandidate(
                    hostId: ref.hostId,
                    agentId: ref.agentId,
                    isPrimaryRouterHost: ref.hostId == primaryHostId,
                    isHostOnline: onlineHostIds.contains(ref.hostId),
                    updatedAtRfc3339: ""
                )
            }
        }

        return OrbitPersonalAgentResolutionLogic.selectPrimary(from: Array(candidatesByKey.values))
    }

    public func openPersonalAgent(hostId: String, agentId: String) {
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        isDrawerOpen = false
        markAgentReadOnCore(hostId: hostId, agentId: agentId)
        selectAgent(hostId: hostId, agentId: agentId)
        refreshPersonalAgentBriefingState()
        hapticLight()
    }

    public func openPersonalAgentOrOverview() {
        if let ref = resolvedPersonalAgentRef {
            openPersonalAgent(hostId: ref.hostId, agentId: ref.agentId)
            return
        }
        // Fallback: open dedicated Personal Agent setup card (never legacy coding-session Overview)
        // and immediately refresh both zero-IO briefing and router discovery in case a PA already exists.
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = true
        isDrawerOpen = false
        closeInlineInspector()
        refreshPersonalAgentBriefingState(openIfDiscovered: true)
        refreshRouterAndMesh()
        hapticLight()
    }

    public func openGlobalOverview() {
        isShowingPersonalAgentSetup = false
        isShowingGlobalOverview = true
        isDrawerOpen = false
        closeInlineInspector()
        refreshRouterAndMesh()
        hapticLight()
    }

    public func refreshPersonalAgentBriefingState(openIfDiscovered: Bool = false) {
        guard let coreRef = core else { return }
        let capturedEpoch = hostSelectionEpoch
        let targetPrimary = syncedPrimaryRouterSelection?.hostId
            ?? primaryRouterCandidate?.hostId
        Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched = await self.fetchPersonalAgentBriefing(primaryRouterHostId: targetPrimary)
            guard self.core === coreRef,
                  self.hostSelectionEpoch == capturedEpoch,
                  let fetched else { return }
            self.personalAgentBriefing = fetched
            if openIfDiscovered,
               self.isShowingPersonalAgentSetup,
               let ref = fetched.personalAgent,
               !ref.agentId.isEmpty {
                self.openPersonalAgent(hostId: ref.hostId, agentId: ref.agentId)
            }
        }
    }

    public func activatePersonalAgentOneClick(candidate: RouterHostCapabilities) async -> String? {
        guard let core else { return OrbitL10n.tr("Orbit core is not ready") }
        let hid = candidate.hostId
        do {
            let existingSnap: RouterStatusSnapshot? = try? await runOnCoreRpcQueue(lane: .userInitiated) {
                try core.getRouterConfig(hostId: hid)
            }
            guard self.core === core else { return OrbitL10n.tr("Orbit core is not ready") }
            let defaultProvider: ProviderKind = existingSnap?.config.provider
                ?? candidate.availableProviders.first
                ?? .claudeCode
            let nextConfig = PersonalRouterConfig(
                enabled: true,
                routerAgentId: existingSnap?.config.routerAgentId ?? candidate.activeRouterAgentId,
                provider: defaultProvider,
                acpAgentId: existingSnap?.config.acpAgentId,
                model: existingSnap?.config.model,
                effort: existingSnap?.config.effort,
                cwd: existingSnap?.config.cwd,
                scope: existingSnap?.config.scope ?? .globalFleet,
                preReviewMode: existingSnap?.config.preReviewMode ?? .mediumRiskOnly,
                shareHostHermesMemory: existingSnap?.config.shareHostHermesMemory ?? candidate.hermesHasExistingMemory,
                soulPromptOverride: existingSnap?.config.soulPromptOverride,
                externalWebhookUrl: existingSnap?.config.externalWebhookUrl,
                hasExternalWebhookSecret: existingSnap?.config.hasExternalWebhookSecret ?? false
            )
            let updated: RouterStatusSnapshot = try await runOnCoreRpcQueue(lane: .userInitiated) {
                try core.updateRouterConfig(
                    hostId: hid,
                    config: nextConfig,
                    externalWebhookSecret: nil,
                    activate: true
                )
            }
            guard self.core === core else { return nil }
            routerStatusByHost[hid] = updated
            let targetAgentId = updated.routerAgent?.agentId
                ?? updated.config.routerAgentId
                ?? candidate.activeRouterAgentId
            setPrimaryRouterSelection(hostId: hid, agentId: targetAgentId)
            reloadHostDetail(hid)
            refreshRouterAndMesh()
            refreshPersonalAgentBriefingState(openIfDiscovered: true)
            if let aid = targetAgentId, !aid.isEmpty {
                openPersonalAgent(hostId: hid, agentId: aid)
            }
            hapticSuccess()
            showToast(OrbitL10n.tr("Personal Agent enabled"))
            return nil
        } catch {
            let msg = OrbitErrorFormatter.humanize(error)
            if self.core === core {
                lastError = msg
            }
            return msg
        }
    }

    public func navigateToSessionFromDeepLink(hostId: String, agentId: String?) {
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        isDrawerOpen = false
        activeSheet = nil
        subagentInspectorTarget = nil
        if inlineSubagentInspectorTarget != nil {
            inlineSubagentInspectorTarget = nil
            if padInspectorTab == .subagent {
                padInspectorTab = .overview
            }
        }
        if let agentId, !agentId.isEmpty {
            selectAgent(hostId: hostId, agentId: agentId)
        } else {
            selectHost(hostId)
        }
    }

    /// Cached pending decisions from active stage + awaiting hosts for the Global Overview triage queue.
    public var globalPendingDecisions: [OrbitGlobalPendingDecision] {
        cachedGlobalPendingDecisions
    }

    nonisolated private static func buildDecisionItems(
        hostId: String, hostName: String, agentId: String, agentTitle: String,
        pendingPermissions: [FfiTimelineItem], pendingQuestions: [FfiTimelineItem],
        pendingPlanApproval: FfiPendingPlanApproval?
    ) -> [OrbitGlobalPendingDecision] {
        var out: [OrbitGlobalPendingDecision] = []
        var seenKeys: Set<String> = []
        for item in pendingPermissions {
            guard case let .permissionRequest(_, rid, title, cmdOrPath, detail, allowed, _, _, planApproval, _, _) = item else { continue }
            let key = "\(hostId)::\(agentId)::\(rid)"
            guard seenKeys.insert(key).inserted else { continue }
            let (toolName, argsJson): (String?, String?) = {
                if case let .generic(tn, args) = detail { return (tn, args) }
                return (nil, nil)
            }()
            let isPlan = planApproval != nil || pendingPlanApproval?.requestId == rid || OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: title,
                commandOrPath: cmdOrPath,
                toolName: toolName,
                argumentsJson: argsJson
            )
            let risk = OrbitBatchApprovalLogic.assessRisk(title: title, commandOrPath: cmdOrPath, toolName: toolName)
            out.append(OrbitGlobalPendingDecision(
                id: key,
                hostId: hostId,
                hostName: hostName,
                agentId: agentId,
                agentTitle: agentTitle,
                requestId: rid,
                title: title,
                commandOrPath: cmdOrPath,
                toolName: toolName,
                argumentsJson: argsJson,
                allowedDecisions: allowed,
                isPlanApproval: isPlan,
                isQuestion: false,
                riskLevel: risk
            ))
        }
        if let plan = pendingPlanApproval {
            let key = "\(hostId)::\(agentId)::\(plan.requestId)"
            if seenKeys.insert(key).inserted {
                out.append(OrbitGlobalPendingDecision(
                    id: key, hostId: hostId, hostName: hostName, agentId: agentId, agentTitle: agentTitle,
                    requestId: plan.requestId, title: plan.planTitle ?? plan.title,
                    commandOrPath: plan.planFilePath ?? "", toolName: nil, argumentsJson: nil,
                    allowedDecisions: [], isPlanApproval: true, isQuestion: false, riskLevel: .high
                ))
            }
        }
        for item in pendingQuestions {
            guard case let .questionRequest(_, rid, questions, _, _) = item else { continue }
            let key = "\(hostId)::\(agentId)::q::\(rid)"
            guard seenKeys.insert(key).inserted else { continue }
            out.append(OrbitGlobalPendingDecision(
                id: key,
                hostId: hostId,
                hostName: hostName,
                agentId: agentId,
                agentTitle: agentTitle,
                requestId: rid,
                title: questions.first?.header ?? OrbitL10n.tr("Input Requested"),
                commandOrPath: questions.first?.question ?? "",
                toolName: nil,
                argumentsJson: nil,
                allowedDecisions: [],
                isPlanApproval: false,
                isQuestion: true,
                riskLevel: .high
            ))
        }
        return out
    }

    func updateActivePendingDecisions(publishEvenIfUnchanged: Bool = false) {
        let next: [OrbitGlobalPendingDecision]
        if let hostId = selectedHostId, let agentId = selectedAgentId, let stage = agentStage,
           agentStageHostId == hostId, stage.agent.map({ $0.agentId == agentId }) ?? true {
            let hostName = hosts.first(where: { $0.hostId == hostId })
                .map { OrbitFormatters.compactHostLabel(for: $0, in: hosts) } ?? hostId
            next = Self.buildDecisionItems(
                hostId: hostId, hostName: hostName, agentId: agentId,
                agentTitle: activeAgent?.title ?? stage.agent?.title ?? "Agent",
                pendingPermissions: stage.pendingPermissions, pendingQuestions: stage.pendingQuestions,
                pendingPlanApproval: stage.pendingPlanApproval
            )
        } else {
            next = []
        }
        guard publishEvenIfUnchanged || activePendingDecisionItems != next else { return }
        activePendingDecisionItems = next
        publishPendingDecisions()
    }

    private func publishPendingDecisions() {
        let selected = OrbitDecisionSessionKey(hostId: selectedHostId ?? "", agentId: selectedAgentId ?? "")
        let ordered = backgroundDecisionCache.keys.filter { $0 != selected }.sorted {
            ($0.hostId, $0.agentId) < ($1.hostId, $1.agentId)
        }
        let next = activePendingDecisionItems + ordered.flatMap { backgroundDecisionCache[$0]?.items ?? [] }
        if cachedGlobalPendingDecisions != next { cachedGlobalPendingDecisions = next }
    }

    private func backgroundDecisionTargets() -> [OrbitDecisionSessionKey: OrbitDecisionTarget] {
        var targets: [OrbitDecisionSessionKey: OrbitDecisionTarget] = [:]
        for host in hosts {
            let compactHostName = OrbitFormatters.compactHostLabel(for: host, in: hosts)
            for agent in hostDetailsByHostId[host.hostId]?.agents ?? []
                where agent.isAwaitingPermission && agent.archivedAtRfc3339 == nil {
                if host.hostId == selectedHostId && agent.agentId == selectedAgentId { continue }
                let key = OrbitDecisionSessionKey(hostId: host.hostId, agentId: agent.agentId)
                targets[key] = OrbitDecisionTarget(
                    version: .init(updatedAtRfc3339: agent.updatedAtRfc3339, isAwaitingPermission: agent.isAwaitingPermission),
                    hostName: compactHostName, title: agent.title
                )
            }
        }
        return targets
    }

    public func refreshGlobalPendingDecisions() {
        let targets = backgroundDecisionTargets()
        backgroundDecisionCache = backgroundDecisionCache.filter { targets[$0.key] != nil }
        for (key, target) in targets {
            if let previous = backgroundDecisionCache[key], previous.target.version == target.version,
               previous.target != target {
                backgroundDecisionCache[key] = previous.withUpdatedLabels(target)
            }
        }
        updateActivePendingDecisions(publishEvenIfUnchanged: false)
        guard let core else { return }
        if backgroundDecisionRefreshInFlight {
            backgroundDecisionRefreshPending = true
            return
        }
        let missing = targets.filter { backgroundDecisionCache[$0.key]?.target.version != $0.value.version }
        guard !missing.isEmpty else { return }
        backgroundDecisionRefreshInFlight = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched: [(OrbitDecisionSessionKey, OrbitBackgroundDecisionEntry)] = await self.runOnCoreRpcQueue {
                return missing.map { key, target in
                    let delta = core.agentStageDeltaRequest(req: FfiAgentStageDeltaRequest(
                        hostId: key.hostId, agentId: key.agentId, sinceRevision: 0, sinceAuxRevision: nil,
                        turnLimit: 1, sinceWindowStartTurnIndex: nil
                    ))
                    let items = Self.buildDecisionItems(
                        hostId: key.hostId, hostName: target.hostName, agentId: key.agentId,
                        agentTitle: target.title, pendingPermissions: delta.pendingPermissions,
                        pendingQuestions: delta.pendingQuestions, pendingPlanApproval: delta.pendingPlanApproval
                    )
                    return (key, OrbitBackgroundDecisionEntry(target: target, items: items))
                }
            }
            self.backgroundDecisionRefreshInFlight = false
            let current = self.backgroundDecisionTargets()
            if self.core === core {
                for (key, entry) in fetched {
                    guard let target = current[key], target.version == entry.target.version else { continue }
                    self.backgroundDecisionCache[key] = entry.withUpdatedLabels(target)
                }
            }
            self.publishPendingDecisions()
            if self.backgroundDecisionRefreshPending {
                self.backgroundDecisionRefreshPending = false
                self.refreshGlobalPendingDecisions()
            }
        }
    }

    public var liveFleetSessions: [(host: FfiHostCard, agent: FfiAgentCard)] {
        var rows: [(host: FfiHostCard, agent: FfiAgentCard)] = []
        for host in hosts {
            let agents = (hostDetailsByHostId[host.hostId]?.agents ?? [])
                .filter { $0.archivedAtRfc3339 == nil && $0.parentAgentId == nil && !$0.isPersonalRouter }
            for agent in agents {
                rows.append((host: host, agent: agent))
            }
        }
        return rows.sorted { lhs, rhs in
            if lhs.agent.isAwaitingPermission != rhs.agent.isAwaitingPermission {
                return lhs.agent.isAwaitingPermission
            }
            if lhs.agent.isForegroundRunning != rhs.agent.isForegroundRunning {
                return lhs.agent.isForegroundRunning
            }
            return lhs.agent.updatedAtRfc3339 > rhs.agent.updatedAtRfc3339
        }
    }

    // MARK: - Plan Approval & Safe Low-Risk Batch Approval

    public func resolvePlanApproval(
        hostId: String? = nil,
        agentId: String? = nil,
        requestId: String,
        action: PlanApprovalAction,
        editedPlanMarkdown: String? = nil,
        feedback: String? = nil,
        targetMode: FfiSessionMode? = nil,
        onComplete: ((Bool, String?) -> Void)? = nil
    ) {
        if requestId.hasPrefix("demo-perm-") {
            resolvePermission(requestId: requestId, decision: action == .approveAndBuild ? "allow" : "deny", onComplete: onComplete)
            return
        }
        let resolvedHost = (hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        let resolvedAgent = (agentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? agentId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedAgentId
        let isExplicitScoped = (hostId != nil || agentId != nil)
        guard let core, let hid = resolvedHost, let aid = resolvedAgent else {
            onComplete?(false, "Host or conversation is no longer active.")
            return
        }
        let coreMode = targetMode?.coreSessionMode
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.resolvePlanApproval(
                        hostId: hid,
                        agentId: aid,
                        permissionRequestId: requestId,
                        action: action,
                        editedPlanMarkdown: editedPlanMarkdown,
                        feedback: feedback,
                        targetMode: coreMode
                    )
                }
                guard let self, self.core === core else {
                    onComplete?(false, nil)
                    return
                }
                self.hapticSuccess()
                switch action {
                case .approveAndBuild:
                    self.showToast(OrbitL10n.tr("Plan approved"))
                case .requestChanges:
                    self.showToast(OrbitL10n.tr("Revisions sent"))
                case .dismiss:
                    self.showToast(OrbitL10n.tr("Plan dismissed"))
                }
                self.reloadAgentStage(hostId: hid, agentId: aid)
                self.timelineChangedSubject.send((hostId: hid, agentId: aid))
                self.refreshGlobalPendingDecisions()
                onComplete?(true, nil)
            } catch {
                let errMsg = OrbitErrorFormatter.humanize(error)
                if let self, self.core === core {
                    if isExplicitScoped {
                        self.showToast(errMsg, isWarning: true)
                    } else {
                        self.lastError = errMsg
                    }
                }
                onComplete?(false, errMsg)
            }
        }
    }

    public func approveLowRiskBatch(decisions: [OrbitGlobalPendingDecision]) {
        guard let core else { return }
        let candidates = decisions.map { item in
            OrbitBatchApprovalCandidate(
                hostId: item.hostId,
                agentId: item.agentId,
                requestId: item.requestId,
                title: item.title,
                commandOrPath: item.commandOrPath,
                toolName: item.toolName,
                argumentsJson: item.argumentsJson,
                allowedDecisions: item.allowedDecisions,
                isQuestion: item.isQuestion
            )
        }
        let safe = OrbitBatchApprovalLogic.selectSafeBatchPermissions(candidates)
        guard !safe.isEmpty else {
            showToast(OrbitL10n.tr("Plans & high-risk actions always require individual review."))
            return
        }
        let grouped = Dictionary(grouping: safe, by: \.hostId)
        Task { @MainActor [weak self] in
            let outcome: (UInt64, UInt64, String?) = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                var totalResolved: UInt64 = 0
                var totalSkipped: UInt64 = 0
                var firstError: String? = nil
                for (hid, items) in grouped {
                    let ids = items.map { FfiPermissionRequestId(agentId: $0.agentId, permissionRequestId: $0.requestId) }
                    do {
                        let result = try core.resolvePermissionsBatch(hostId: hid, items: ids, decision: "allow")
                        totalResolved += result.resolvedCount
                        totalSkipped += result.skippedCount
                    } catch {
                        if firstError == nil { firstError = OrbitErrorFormatter.humanize(error) }
                    }
                }
                return (totalResolved, totalSkipped, firstError)
            }
            guard let self, self.core === core else { return }
            if let err = outcome.2, outcome.0 == 0 {
                self.lastError = err
            } else {
                self.hapticSuccess()
                let msg = outcome.1 > 0
                    ? "Approved \(outcome.0) · Skipped \(outcome.1)"
                    : "Approved \(outcome.0)"
                self.showToast(msg)
            }
            var notifiedScopes: Set<String> = []
            for item in safe {
                let key = "\(item.hostId)::\(item.agentId)"
                if notifiedScopes.insert(key).inserted {
                    self.timelineChangedSubject.send((hostId: item.hostId, agentId: item.agentId))
                }
            }
            if let hid = self.selectedHostId, let aid = self.selectedAgentId {
                self.reloadAgentStage(hostId: hid, agentId: aid)
            }
            self.refreshGlobalPendingDecisions()
        }
    }

    // MARK: - Global Cross-Host Search (Local FTS5 + Remote Hosts)

    public func performGlobalSearch(query rawQuery: String, hostId: String? = nil) {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        globalSearchQuery = rawQuery
        searchGeneration &+= 1
        let generation = searchGeneration
        searchHostId = hostId
        guard !q.isEmpty, let core else {
            globalSearchHits = []
            globalSearchRemoteQueried = 0
            globalSearchRemoteFailed = 0
            isSearchingGlobal = false
            return
        }
        isSearchingGlobal = true
        let req = SearchMessagesRequest(query: q, hostId: hostId, agentId: nil, limit: 60)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result: ([ConversationSearchHit], UInt32, UInt32) = await self.runOnCoreRpcQueue(lane: .userInitiated) {
                if let res = try? core.searchMessagesRemote(req: req) {
                    return (res.hits.filter { hostId == nil || $0.hostId == hostId }, res.remoteHostsQueried, res.remoteHostsFailed)
                }
                let local = core.searchMessages(query: q, limit: 50)
                let converted = local.filter { hostId == nil || $0.hostId == hostId }.map { hit in
                    ConversationSearchHit(
                        hostId: hit.hostId,
                        hostName: hit.hostName,
                        agentId: hit.agentId,
                        seq: hit.seq,
                        turnId: nil,
                        role: hit.role,
                        title: hit.title,
                        projectName: hit.projectName,
                        snippet: hit.snippet,
                        updatedAtRfc3339: hit.updatedAtRfc3339,
                        isRemote: false,
                        isUnloaded: false
                    )
                }
                return (converted, 0, 1)
            }
            guard self.core === core,
                  self.searchGeneration == generation,
                  self.searchHostId == hostId,
                  self.globalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q else { return }
            self.globalSearchHits = result.0
            self.globalSearchRemoteQueried = result.1
            self.globalSearchRemoteFailed = result.2
            self.isSearchingGlobal = false
        }
    }

    // MARK: - Personal Router & Fleet Mesh Management

    public var primaryRouterCandidate: RouterHostCapabilities? {
        if let savedHostId = syncedPrimaryRouterSelection?.hostId,
           let matched = routerHostCandidates.first(where: { $0.hostId == savedHostId }) {
            return matched
        }
        return routerHostCandidates.first(where: { $0.routerEnabled && $0.online })
            ?? routerHostCandidates.sorted(by: { $0.recommendedScore > $1.recommendedScore }).first
    }

    public func refreshRouterAndMesh() {
        guard let core else { return }
        routerRefreshGeneration &+= 1
        let generation = routerRefreshGeneration
        routerBusy = true
        let hostIds = hosts.map(\.hostId)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched: ([RouterHostCapabilities], [String: [ConnectedHostSummary]], [String: RouterStatusSnapshot], FfiPrimaryRouterSelection?) =
                await self.runOnCoreRpcQueue(lane: .userInitiated) {
                    let candidates = (try? core.discoverFleetRouterHosts()) ?? []
                    let mesh = (try? core.getFleetMeshSnapshot()) ?? [:]
                    var statuses: [String: RouterStatusSnapshot] = [:]
                    for hid in hostIds {
                        if let snap = try? core.getRouterConfig(hostId: hid) {
                            statuses[hid] = snap
                        }
                    }
                    let primarySelection = core.getPrimaryRouterSelection()
                    return (candidates, mesh, statuses, primarySelection)
                }
            guard self.core === core, self.routerRefreshGeneration == generation else { return }
            self.routerHostCandidates = fetched.0
            self.fleetMeshSnapshot = fetched.1
            self.routerStatusByHost = fetched.2
            self.syncedPrimaryRouterSelection = fetched.3
            self.routerBusy = false
        }
    }

    public func updatePersonalRouterConfig(
        hostId: String,
        config: PersonalRouterConfig,
        webhookSecret: String? = nil,
        activate: Bool = true
    ) {
        guard let core else { return }
        routerBusy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated: RouterStatusSnapshot = try await self.runOnCoreRpcQueue(lane: .userInitiated) {
                    try core.updateRouterConfig(
                        hostId: hostId,
                        config: config,
                        externalWebhookSecret: webhookSecret,
                        activate: activate
                    )
                }
                guard self.core === core else { return }
                self.routerStatusByHost[hostId] = updated
                if activate || config.enabled {
                    self.setPrimaryRouterSelection(
                        hostId: hostId,
                        agentId: updated.config.routerAgentId ?? updated.routerAgent?.agentId
                    )
                }
                self.routerBusy = false
                self.hapticSuccess()
                self.showToast("Updated Personal Agent")
                self.refreshRouterAndMesh()
            } catch {
                guard self.core === core else { return }
                self.routerBusy = false
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func updateFleetMeshPeer(
        hostId: String, registrationId: String, label: String? = nil, enabled: Bool? = nil
    ) {
        Task { [weak self] in
            _ = await self?.updateFleetMeshPeerWithOutcome(
                hostId: hostId, registrationId: registrationId, label: label, enabled: enabled
            )
        }
    }

    public func updateFleetMeshPeerWithOutcome(
        hostId: String, registrationId: String, label: String? = nil, enabled: Bool? = nil
    ) async -> Bool {
        guard let core else { return false }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateMeshPeer(hostId: hostId, registrationId: registrationId, label: label, enabled: enabled)
            }
            guard self.core === core else { return false }
            hapticLight()
            refreshRouterAndMesh()
            return true
        } catch {
            if self.core === core {
                lastError = OrbitErrorFormatter.humanize(error)
            }
            return false
        }
    }

    /// Sends a quick prompt from the Personal Agent Overview dock to the active Personal Router agent.
    /// Never silently creates an ordinary coding session if Personal Agent is not yet configured.
    public func submitPersonalAgentOverviewPrompt(_ rawText: String) {
        let prompt = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        personalAgentDraftPrompt = ""

        if let ref = resolvedPersonalAgentRef {
            openPersonalAgent(hostId: ref.hostId, agentId: ref.agentId)
            // Dispatch cleanly without clobbering any unsent Personal Agent draft or accidentally
            // attaching leftover files/quotes/directives from that saved draft.
            dispatchPromptInputs(
                hostId: ref.hostId,
                agentId: ref.agentId,
                rawInput: prompt,
                explicitDirective: nil,
                contexts: [],
                quotes: [],
                replaceExistingGoal: false
            )
            stageState.userPromptSubmittedVersion &+= 1
            hapticSuccess()
            return
        }

        if hosts.isEmpty {
            presentSheetSafely(.qrPair)
        } else {
            isShowingGlobalOverview = false
            isShowingPersonalAgentSetup = true
            refreshRouterAndMesh()
            hapticWarning()
            showToast(OrbitL10n.tr("Enable Personal Agent first"), isWarning: true)
        }
    }
}
