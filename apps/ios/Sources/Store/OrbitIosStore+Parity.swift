import Combine
import Foundation
import SwiftUI
import UIKit
import UserNotifications

// MARK: - Core Enum Conversions (Ffi* <-> M2-Core Protocol Enums)

extension FfiProviderKind {
    public var coreProviderKind: ProviderKind {
        switch self {
        case .antigravity: return .antigravity
        case .codex: return .codex
        case .claudeCode: return .claudeCode
        case .openCode: return .openCode
        case .geminiCli: return .geminiCli
        case .cursorAgent: return .cursorAgent
        case .copilot: return .copilot
        case .goose: return .goose
        case .pi: return .pi
        case .kimi: return .kimi
        case .cline: return .cline
        case .mistralVibe: return .mistralVibe
        case .augment: return .augment
        case .acp: return .acp
        }
    }
}

extension ProviderKind {
    public var ffiProviderKind: FfiProviderKind {
        switch self {
        case .antigravity: return .antigravity
        case .codex: return .codex
        case .claudeCode: return .claudeCode
        case .openCode: return .openCode
        case .geminiCli: return .geminiCli
        case .cursorAgent: return .cursorAgent
        case .copilot: return .copilot
        case .goose: return .goose
        case .pi: return .pi
        case .kimi: return .kimi
        case .cline: return .cline
        case .mistralVibe: return .mistralVibe
        case .augment: return .augment
        case .acp: return .acp
        }
    }
}

extension FfiSessionMode {
    public var coreSessionMode: SessionMode {
        switch self {
        case .default: return .default
        case .auto: return .auto
        case .plan: return .plan
        case .acceptEdits: return .acceptEdits
        case .fullAccess: return .fullAccess
        case let .custom(name): return .custom(name)
        }
    }
}

extension FfiReasoningEffort {
    public var coreReasoningEffort: ReasoningEffort {
        switch self {
        case .off: return .off
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        case .max: return .max
        case .ultra: return .ultra
        }
    }
}

extension FfiPushPreferences {
    public var asPushPreferences: PushPreferences {
        PushPreferences(
            enabled: enabled,
            notifyPermissionRequired: notifyPermissionRequired,
            notifyTurnCompleted: notifyTurnCompleted,
            notifyAgentError: notifyAgentError,
            notifyGoalFinished: notifyGoalFinished,
            notifyTimerFired: notifyTimerFired,
            includeMessagePreview: includeMessagePreview,
            quietHoursEnabled: quietHoursEnabled,
            quietStartHour: quietStartHour,
            quietEndHour: quietEndHour,
            pushGatewayUrl: pushGatewayUrl,
            hasGatewayAuthToken: hasGatewayAuthToken
        )
    }
}

// MARK: - Global Overview Pending Decision Item

public struct OrbitGlobalPendingDecision: Identifiable, Equatable, Sendable {
    public let id: String
    public let hostId: String
    public let hostName: String
    public let agentId: String
    public let agentTitle: String
    public let requestId: String
    public let title: String
    public let commandOrPath: String
    public let toolName: String?
    public let argumentsJson: String?
    public let allowedDecisions: [String]
    public let isPlanApproval: Bool
    public let isQuestion: Bool
    public let riskLevel: OrbitPermissionRiskLevel

    public var isSafeForBatchAllow: Bool {
        !isQuestion && !isPlanApproval && (riskLevel == .low || riskLevel == .medium)
            && OrbitBatchApprovalLogic.permitsSingleAllowDecision(allowedDecisions)
    }
}

struct OrbitDecisionSessionKey: Hashable, Sendable {
    let hostId: String
    let agentId: String
}

struct OrbitDecisionTarget: Equatable, Sendable {
    struct Version: Equatable, Sendable {
        let updatedAtRfc3339: String
        let isAwaitingPermission: Bool
    }
    let version: Version
    let hostName: String
    let title: String
}

struct OrbitBackgroundDecisionEntry: Sendable {
    let target: OrbitDecisionTarget
    let items: [OrbitGlobalPendingDecision]

    func withUpdatedLabels(_ next: OrbitDecisionTarget) -> Self {
        guard next != target else { return self }
        return Self(target: next, items: items.map { item in
            OrbitGlobalPendingDecision(
                id: item.id, hostId: item.hostId, hostName: next.hostName, agentId: item.agentId,
                agentTitle: next.title, requestId: item.requestId, title: item.title, commandOrPath: item.commandOrPath,
                toolName: item.toolName, argumentsJson: item.argumentsJson, allowedDecisions: item.allowedDecisions,
                isPlanApproval: item.isPlanApproval, isQuestion: item.isQuestion, riskLevel: item.riskLevel
            )
        })
    }
}

@MainActor
private final class OrbitDeferredPushRegistry {
    private final class Entry {
        weak var store: OrbitIosStore?
        var pendingApnsToken: String?
        var pendingLiveActivityToken: String?
        var pendingPushActions: [OrbitDeepLinkAction] = []
        var pendingOnlineRegistration: Bool = false
        var readyCancellable: AnyCancellable?
        var hostsCancellable: AnyCancellable?

        init(store: OrbitIosStore) {
            self.store = store
        }

        var hasPendingCoreWork: Bool {
            pendingApnsToken != nil
                || pendingLiveActivityToken != nil
                || !pendingPushActions.isEmpty
        }

        var isEmpty: Bool {
            !hasPendingCoreWork && !pendingOnlineRegistration
        }
    }

    static let shared = OrbitDeferredPushRegistry()
    private var entries: [ObjectIdentifier: Entry] = [:]

    private func pruneStaleEntries() {
        entries = entries.filter { $0.value.store != nil }
    }

    private func entry(for store: OrbitIosStore, create: Bool) -> Entry? {
        pruneStaleEntries()
        let id = ObjectIdentifier(store)
        if let existing = entries[id], existing.store === store {
            return existing
        }
        guard create else { return nil }
        let created = Entry(store: store)
        entries[id] = created
        return created
    }

    private func cleanupIfEmpty(for id: ObjectIdentifier) {
        guard let existing = entries[id] else { return }
        if !existing.hasPendingCoreWork {
            existing.readyCancellable?.cancel()
            existing.readyCancellable = nil
        }
        if !existing.pendingOnlineRegistration {
            existing.hostsCancellable?.cancel()
            existing.hostsCancellable = nil
        }
        if existing.store == nil || existing.isEmpty {
            existing.readyCancellable?.cancel()
            existing.hostsCancellable?.cancel()
            entries.removeValue(forKey: id)
        }
    }

    private func observeCoreReady(for store: OrbitIosStore, entry: Entry) {
        guard entry.readyCancellable == nil else { return }
        entry.readyCancellable = store.$isCoreReady
            .filter { $0 }
            .sink { [weak self, weak store] _ in
                Task { @MainActor [weak self, weak store] in
                    guard let self, let store, store.core != nil else { return }
                    self.flushCoreReady(for: store)
                }
            }
    }

    func enqueueApnsToken(_ token: String, for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        entry.pendingApnsToken = token
        observeCoreReady(for: store, entry: entry)
    }

    func clearPendingApnsToken(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false) else { return }
        entry.pendingApnsToken = nil
        cleanupIfEmpty(for: id)
    }

    func enqueueLiveActivityToken(_ token: String, for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        entry.pendingLiveActivityToken = token
        observeCoreReady(for: store, entry: entry)
    }

    func clearPendingLiveActivityToken(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false) else { return }
        entry.pendingLiveActivityToken = nil
        cleanupIfEmpty(for: id)
    }

    func enqueuePushAction(_ action: OrbitDeepLinkAction, for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        if entry.pendingPushActions.last != action {
            entry.pendingPushActions.append(action)
        }
        observeCoreReady(for: store, entry: entry)
    }

    func deferOnlineDeviceRegistration(for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        entry.pendingOnlineRegistration = true
        guard entry.hostsCancellable == nil else { return }
        entry.hostsCancellable = store.$hosts
            .filter { hosts in
                hosts.contains { OrbitFormatters.isHostOnline($0.connectionState) }
            }
            .sink { [weak self, weak store] _ in
                Task { @MainActor [weak self, weak store] in
                    guard let self, let store, store.core != nil else { return }
                    self.flushOnlineRegistration(for: store)
                }
            }
    }

    func clearPendingOnlineRegistration(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false) else { return }
        entry.pendingOnlineRegistration = false
        cleanupIfEmpty(for: id)
    }

    private func flushCoreReady(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false), store.core != nil else { return }
        let apnsToken = entry.pendingApnsToken
        let liveToken = entry.pendingLiveActivityToken
        let actions = entry.pendingPushActions
        entry.pendingApnsToken = nil
        entry.pendingLiveActivityToken = nil
        entry.pendingPushActions.removeAll()
        cleanupIfEmpty(for: id)

        if let apnsToken {
            store.handleApnsDeviceToken(apnsToken)
        }
        if let liveToken {
            store.handleLiveActivityPushToken(liveToken)
        }
        for action in actions {
            store.dispatchPushDeepLinkAction(action)
        }
    }

    private func flushOnlineRegistration(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false), store.core != nil else { return }
        guard store.hosts.contains(where: { OrbitFormatters.isHostOnline($0.connectionState) }) else {
            return
        }
        entry.pendingOnlineRegistration = false
        cleanupIfEmpty(for: id)

        if let deviceToken = store.apnsDeviceTokenHex, !deviceToken.isEmpty {
            store.registerPushDeviceAcrossOnlineHosts(
                deviceToken: deviceToken,
                liveActivityToken: store.liveActivityTokenHex
            )
        } else if let liveToken = store.liveActivityTokenHex, !liveToken.isEmpty {
            store.handleLiveActivityPushToken(liveToken)
        }
    }
}

// MARK: - 5.0 Parity Store Methods (Push, Live Activity, Plan/Batch Approvals, Export, Search, Router & Mesh)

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

        if let cur = currentHostDetail {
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
            let existingSnap: RouterStatusSnapshot? = try? await Task.detached(priority: .userInitiated) {
                try core.getRouterConfig(hostId: hid)
            }.value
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
            let updated: RouterStatusSnapshot = try await Task.detached(priority: .userInitiated) {
                try core.updateRouterConfig(
                    hostId: hid,
                    config: nextConfig,
                    externalWebhookSecret: nil,
                    activate: true
                )
            }.value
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
            lastError = msg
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
                try await Task.detached(priority: .userInitiated) {
                    try core.resolvePlanApproval(
                        hostId: hid,
                        agentId: aid,
                        permissionRequestId: requestId,
                        action: action,
                        editedPlanMarkdown: editedPlanMarkdown,
                        feedback: feedback,
                        targetMode: coreMode
                    )
                }.value
                guard let self else {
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
                if isExplicitScoped {
                    self?.showToast(errMsg, isWarning: true)
                } else {
                    self?.lastError = errMsg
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
            let outcome: (UInt64, UInt64, String?) = await Task.detached(priority: .userInitiated) {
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
            }.value
            guard let self else { return }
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

    // MARK: - APNs Push Notifications & ActivityKit Live Activity

    public func bindLiveActivityManager() {
        OrbitLiveActivityManager.shared.onLiveActivityTokenUpdated = { [weak self] tokenHex in
            self?.handleLiveActivityPushToken(tokenHex)
        }
        syncLiveActivityFromFleetState()
    }

    public func setLiveActivitiesEnabled(_ enabled: Bool) {
        liveActivitiesEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "orbit.ios.liveActivitiesEnabled")
        syncLiveActivityFromFleetState()
    }

    public func requestPushPermissionsAndRegister() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            DispatchQueue.main.async { [weak self] in
                if let error {
                    self?.lastError = OrbitErrorFormatter.humanize(error)
                    return
                }
                guard granted else {
                    self?.showToast("Notifications disabled in iOS Settings")
                    return
                }
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    public func handleApnsDeviceToken(_ tokenHex: String) {
        let cleanToken = tokenHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }
        if apnsDeviceTokenHex != cleanToken {
            apnsDeviceTokenHex = cleanToken
        }
        guard let core else {
            OrbitDeferredPushRegistry.shared.enqueueApnsToken(cleanToken, for: self)
            return
        }
        OrbitDeferredPushRegistry.shared.clearPendingApnsToken(for: self)
        coreWriteQueue.async { _ = try? core.registerPushToken(platform: "apns", token: cleanToken) }
        registerPushDeviceAcrossOnlineHosts(deviceToken: cleanToken, liveActivityToken: liveActivityTokenHex)
    }

    public func handleApnsRegistrationError(_ error: Error) {
        #if !targetEnvironment(simulator)
        lastError = OrbitErrorFormatter.humanize(error)
        #endif
    }

    private func resolvePushDeviceId() async -> String {
        if let pushDeviceIdTask { return await pushDeviceIdTask.value }
        let task = Task.detached(priority: .utility) { OrbitKeychain.shared.stablePushDeviceId() }
        pushDeviceIdTask = task
        return await task.value
    }

    public func handleLiveActivityPushToken(_ tokenHex: String) {
        let cleanToken = tokenHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }
        if liveActivityTokenHex != cleanToken {
            liveActivityTokenHex = cleanToken
        }
        guard let core else {
            OrbitDeferredPushRegistry.shared.enqueueLiveActivityToken(cleanToken, for: self)
            return
        }
        OrbitDeferredPushRegistry.shared.clearPendingLiveActivityToken(for: self)
        let onlineHosts = hosts.filter { OrbitFormatters.isHostOnline($0.connectionState) }
        guard !onlineHosts.isEmpty else {
            OrbitDeferredPushRegistry.shared.deferOnlineDeviceRegistration(for: self)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deviceId = await self.resolvePushDeviceId()
            let latestSnap: FfiPushDevicesSnapshot? = await Task.detached(priority: .utility) {
                var snap: FfiPushDevicesSnapshot? = nil
                for host in onlineHosts {
                    if let next = try? core.registerLiveActivityToken(
                        hostId: host.hostId,
                        deviceId: deviceId,
                        liveActivityToken: cleanToken
                    ) {
                        snap = next
                    }
                }
                return snap
            }.value
            if let latestSnap, self.core === core {
                self.pushDevicesSnapshot = latestSnap
            }
        }
    }

    public func handlePushNotificationTap(userInfo: [AnyHashable: Any]) {
        guard let action = OrbitPushDeepLinkLogic.parseNotificationUserInfo(userInfo) else { return }
        guard core != nil else {
            OrbitDeferredPushRegistry.shared.enqueuePushAction(action, for: self)
            return
        }
        dispatchPushDeepLinkAction(action)
    }

    fileprivate func dispatchPushDeepLinkAction(_ action: OrbitDeepLinkAction) {
        switch action {
        case let .openSession(hostId, agentId):
            navigateToSessionFromDeepLink(hostId: hostId, agentId: agentId)
        case let .pairHost(uri):
            handleScannedOrPastedUri(uri)
        case let .syncLogin(uri):
            handleScannedOrPastedUri(uri)
        }
    }

    public func registerPushDeviceAcrossOnlineHosts(deviceToken: String, liveActivityToken: String?) {
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }
        guard let core else {
            OrbitDeferredPushRegistry.shared.enqueueApnsToken(cleanToken, for: self)
            return
        }
        let onlineHosts = hosts.filter { OrbitFormatters.isHostOnline($0.connectionState) }
        guard !onlineHosts.isEmpty else {
            OrbitDeferredPushRegistry.shared.deferOnlineDeviceRegistration(for: self)
            return
        }
        OrbitDeferredPushRegistry.shared.clearPendingOnlineRegistration(for: self)
        let deviceName = UIDevice.current.name
        #if DEBUG
        let isSandbox = true
        #else
        let isSandbox = false
        #endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deviceId = await self.resolvePushDeviceId()
            let req = FfiRegisterPushDeviceRequest(
                deviceId: deviceId,
                platform: .apns,
                deviceName: deviceName,
                deviceToken: cleanToken,
                sandbox: isSandbox,
                liveActivityToken: liveActivityToken
            )
            let latestSnap: FfiPushDevicesSnapshot? = await Task.detached(priority: .utility) {
                var snap: FfiPushDevicesSnapshot? = nil
                for host in onlineHosts {
                    if let next = try? core.registerPushDevice(hostId: host.hostId, req: req) {
                        snap = next
                    }
                }
                return snap
            }.value
            if let latestSnap, self.core === core {
                self.pushDevicesSnapshot = latestSnap
            }
        }
    }

    public func refreshPushDevices() {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        pushBusy = true
        Task { @MainActor [weak self] in
            let snap: FfiPushDevicesSnapshot? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                try? core.listPushDevices(hostId: hid)
            }
            guard let self,
                  self.core === core,
                  self.selectedHostId == hid,
                  self.hostSelectionEpoch == hostEpoch else { return }
            self.pushBusy = false
            if let snap {
                self.pushDevicesSnapshot = snap
            }
        }
    }

    public func updatePushPreferences(_ prefs: PushPreferences) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        pushBusy = true
        let req = UpdatePushPreferencesRequest(
            preferences: prefs,
            gatewayAuthToken: nil,
            keepExistingGatewayToken: true
        )
        Task { @MainActor [weak self] in
            do {
                let snap: FfiPushDevicesSnapshot = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.updatePushPreferences(hostId: hid, req: req)
                }
                guard let self,
                      self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.pushDevicesSnapshot = snap
                self.hapticLight()
            } catch {
                guard let self,
                      self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func sendTestPushNotification() {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        pushBusy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deviceId = await self.resolvePushDeviceId()
            do {
                let res: PushTestResultView = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.testPushNotification(hostId: hid, deviceId: deviceId)
                }
                guard self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.hapticSuccess()
                self.showToast("\(res.delivered)/\(res.attempted) · \(res.detail)")
            } catch {
                guard self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func syncLiveActivityFromFleetState() {
        syncLiveActivityFromFleetState(stageAgent: nil)
    }

    func syncLiveActivityFromFleetState(stageAgent: FfiAgentCard?) {
        let manager = OrbitLiveActivityManager.shared
        guard liveActivitiesEnabled else {
            manager.submitPresentation(.disabled)
            return
        }
        let stageCardForSelected: FfiAgentCard? = {
            if let stageAgent { return stageAgent }
            if let sa = stageState.agentStage?.agent,
               sa.agentId == selectedAgentId,
               (agentStageHostId == nil || agentStageHostId == selectedHostId) {
                if let detailCard = activeAgent, sa.latestSeq <= detailCard.latestSeq {
                    return detailCard
                }
                return sa
            }
            return activeAgent
        }()

        func makeCandidate(host: FfiHostCard, agent: FfiAgentCard) -> OrbitLiveActivityCandidate {
            let isSelected = host.hostId == selectedHostId && agent.agentId == selectedAgentId
            let pending = max(agent.isAwaitingPermission ? 1 : 0, isSelected ? activePendingDecisionItems.count : 0)
            return OrbitLiveActivityCandidate(
                hostId: host.hostId,
                agentId: agent.agentId,
                isSelected: isSelected,
                isForegroundRunning: agent.isForegroundRunning,
                isAwaitingPermission: agent.isAwaitingPermission,
                hasPendingAsyncWork: agent.hasPendingAsyncWork || agent.hasRunningSubagents,
                pendingDecisionCount: pending
            )
        }

        var entriesByKey: [String: (host: FfiHostCard, agent: FfiAgentCard)] = [:]
        let selectedCandidate: OrbitLiveActivityCandidate? = {
            guard let host = activeHost, let agent = stageCardForSelected else { return nil }
            entriesByKey["\(host.hostId)::\(agent.agentId)"] = (host, agent)
            return makeCandidate(host: host, agent: agent)
        }()

        let trackedCandidate: OrbitLiveActivityCandidate? = {
            guard let previous = manager.lastPresentedSession,
                  let host = hosts.first(where: { $0.hostId == previous.hostId }) else { return nil }
            let resolved: FfiAgentCard?
            if host.hostId == selectedHostId, let stageCardForSelected, stageCardForSelected.agentId == previous.agentId {
                resolved = stageCardForSelected
            } else {
                resolved = hostDetailsByHostId[host.hostId]?.agents.first(where: { $0.agentId == previous.agentId })
            }
            guard let agent = resolved else { return nil }
            entriesByKey["\(host.hostId)::\(agent.agentId)"] = (host, agent)
            return makeCandidate(host: host, agent: agent)
        }()

        var otherCandidates: [OrbitLiveActivityCandidate] = []
        for entry in liveFleetSessions {
            let isSelected = entry.host.hostId == selectedHostId && entry.agent.agentId == selectedAgentId
            if isSelected { continue }
            guard entry.agent.isAwaitingPermission || entry.agent.isForegroundRunning else { continue }
            entriesByKey["\(entry.host.hostId)::\(entry.agent.agentId)"] = entry
            otherCandidates.append(makeCandidate(host: entry.host, agent: entry.agent))
        }

        guard let chosen = OrbitLiveActivityStabilityLogic.selectPriorityCandidate(
            selected: selectedCandidate,
            currentlyTracked: trackedCandidate,
            otherActiveCandidates: otherCandidates
        ),
              let target = entriesByKey["\(chosen.hostId)::\(chosen.agentId)"] else {
            manager.submitPresentation(.noSession)
            return
        }

        let agent = target.agent
        let isActive = target.host.hostId == selectedHostId && agent.agentId == selectedAgentId
        let pending = max(agent.isAwaitingPermission ? 1 : 0, isActive ? activePendingDecisionItems.count : 0)
        // Keep Live Activity alive in-place when tracking a session with active subagents/async work
        // so brief parent idle gaps between subagent waves don't end and re-request a fresh banner.
        let effectivelyRunning = agent.isForegroundRunning
            || (chosen.hasPendingAsyncWork && manager.isActivityActive
                && manager.lastPresentedSession?.hostId == target.host.hostId
                && manager.lastPresentedSession?.agentId == agent.agentId)
        let resolvedTurnStartedAtMs: Int64? = agent.foregroundStartedAtMs
            ?? (isActive ? stageState.agentStage?.turns.last?.startedAtMs : nil)
        manager.submitPresentation(.session(.init(
            hostId: target.host.hostId,
            hostName: OrbitFormatters.compactHostLabel(for: target.host, in: hosts),
            agentId: agent.agentId,
            agentTitle: agent.title,
            providerLabel: agent.providerLabel,
            statusLabel: agent.statusLabel,
            isRunning: effectivelyRunning,
            pendingDecisionCount: pending,
            turnStartedAtMs: resolvedTurnStartedAtMs
        )))
    }

    // MARK: - Transcript Export & Session Usage

    public func exportActiveTranscript(
        format: FfiExportFormat,
        includeThinking: Bool,
        includeToolCalls: Bool,
        includeTimestamps: Bool
    ) async throws -> (exported: FfiExportedTranscript, fileURL: URL) {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let options = FfiExportOptions(
            format: format,
            includeThinking: includeThinking,
            includeToolCalls: includeToolCalls,
            includeTimestamps: includeTimestamps
        )
        let exported: FfiExportedTranscript = try await Task.detached(priority: .userInitiated) {
            try core.exportAgentTranscript(hostId: hid, agentId: aid, options: options)
        }.value

        let safeName = (exported.suggestedFilename as NSString).lastPathComponent
        let finalName = ["", ".", "..", "/"].contains(safeName) ? "orbit-transcript.md" : safeName
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-exports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent(finalName)
        try Data(exported.content.utf8).write(to: fileURL, options: [.atomic])
        return (exported, fileURL)
    }

    public func refreshActiveSessionUsage() {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId, !aid.hasPrefix("opt_") else {
            activeSessionUsage = nil
            return
        }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            let usage: SessionUsage? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                try? core.getSessionUsage(hostId: hid, agentId: aid)
            }
            guard let self,
                  self.core === core,
                  self.hostSelectionEpoch == hostEpoch,
                  self.selectedHostId == hid,
                  self.selectedAgentId == aid else { return }
            self.activeSessionUsage = usage
        }
    }

    // MARK: - Context Occupancy & Host Usage Insights

    internal func resetActiveSessionOccupancyState(clearInsights: Bool) {
        if activeSessionUsage != nil { activeSessionUsage = nil }
        if activeContextOccupancy != nil { activeContextOccupancy = nil }
        contextOccupancyFetchEpoch &+= 1
        contextOccupancyPollTask?.cancel()
        contextOccupancyPollTask = nil
        lastOccupancyLatestSeq = 0
        lastOccupancyRunningState = false
        lastOccupancyFetchAtMs = 0
        if clearInsights {
            if usageInsights != nil { usageInsights = nil }
            usageInsightsFetchEpoch &+= 1
        }
    }

    internal func observeActiveAgentOccupancySignals() {
        syncContextOccupancyPolling()
        guard let aid = selectedAgentId, !aid.isEmpty, !aid.hasPrefix("opt_") else {
            return
        }
        let nowRunning = isActiveAgentRunning
        let nowSeq = max(agentStage?.latestSeq ?? 0, activeAgent?.latestSeq ?? 0)
        let settledTransition = lastOccupancyRunningState && !nowRunning
        lastOccupancyRunningState = nowRunning
        lastOccupancyLatestSeq = nowSeq

        if settledTransition, activeSessionUsage != nil {
            refreshActiveSessionUsage()
        }
    }

    /// Context occupancy is fetched strictly on-demand (opening the `•••` menu, viewing
    /// `ContextOccupancyDetailSheet`, or tapping Refresh/Compact). Never run background polling loops.
    internal func syncContextOccupancyPolling() {
        contextOccupancyPollTask?.cancel()
        contextOccupancyPollTask = nil
    }

    public func refreshContextOccupancy(force: Bool = false) {
        guard let hid = selectedHostId,
              !hid.isEmpty,
              let aid = selectedAgentId,
              !aid.isEmpty,
              !aid.hasPrefix("opt_") else {
            contextOccupancyFetchEpoch &+= 1
            if activeContextOccupancy != nil {
                activeContextOccupancy = nil
            }
            return
        }
        guard let core else { return }
        let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: Date().timeIntervalSince1970)
        if !force && (nowMs - lastOccupancyFetchAtMs) < 2_500 {
            return
        }
        lastOccupancyFetchAtMs = nowMs
        contextOccupancyFetchEpoch &+= 1
        let epoch = contextOccupancyFetchEpoch
        let hostEpoch = hostSelectionEpoch
        let selectionGen = stageSelectionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let breakdown: FfiContextOccupancyBreakdown? = await self.runOnCoreRpcQueue {
                try? core.getContextOccupancy(hostId: hid, agentId: aid)
            }
            guard !Task.isCancelled,
                  self.core === core,
                  self.contextOccupancyFetchEpoch == epoch,
                  self.hostSelectionEpoch == hostEpoch,
                  self.stageSelectionGeneration == selectionGen,
                  self.selectedHostId == hid,
                  self.selectedAgentId == aid else {
                return
            }
            if let breakdown,
               breakdown.agentId.isEmpty || breakdown.agentId == aid,
               self.activeContextOccupancy != breakdown {
                self.activeContextOccupancy = breakdown
            }
        }
    }

    public func setUsageInsightsDays(_ days: UInt32) {
        let clamped: UInt32 = (days == 7) ? 7 : 30
        if usageInsightsDays != clamped {
            usageInsightsDays = clamped
        }
        refreshUsageInsights(days: clamped)
    }

    public func refreshUsageInsights(days: UInt32? = nil) {
        let targetDays: UInt32 = (days ?? usageInsightsDays) == 7 ? 7 : 30
        if usageInsightsDays != targetDays {
            usageInsightsDays = targetDays
        }
        guard let core, let hid = selectedHostId, !hid.isEmpty else {
            usageInsights = nil
            return
        }
        usageInsightsFetchEpoch &+= 1
        let epoch = usageInsightsFetchEpoch
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot: FfiUsageInsightsSnapshot? = await self.runOnCoreRpcQueue {
                try? core.getUsageInsights(hostId: hid, days: targetDays)
            }
            guard self.core === core,
                  self.hostSelectionEpoch == hostEpoch,
                  self.usageInsightsFetchEpoch == epoch,
                  self.selectedHostId == hid,
                  self.usageInsightsDays == targetDays else {
                return
            }
            if let snapshot, self.usageInsights != snapshot {
                self.usageInsights = snapshot
            }
        }
    }

    public func compactActiveSessionContext() {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId, !aid.hasPrefix("opt_") else {
            hapticWarning()
            showToast("Start a session first to compact context")
            return
        }
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let busySnap = isActiveAgentTurnBusy
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
        hapticLight()
        Task { @MainActor [weak self] in
            let item = QueuedPromptItem(
                text: "/compact",
                slashDirective: .compact,
                attachedContexts: [],
                quotedDiffSnippets: []
            )
            let composed: FfiComposedPrompt = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                let composed = core.composePrompt(
                    req: FfiComposePromptRequest(
                        provider: providerSnap,
                        rawText: "/compact",
                        explicitDirective: .compact,
                        hostId: hid,
                        cwd: cwdSnap,
                        contexts: [],
                        quotes: [],
                        pastes: []
                    )
                )
                guard !composed.isEmpty else { return composed }
                if busySnap {
                    if useServerQueue {
                        _ = core.enqueuePrompt(
                            hostId: hid,
                            agentId: aid,
                            prompt: composed.wirePrompt,
                            displayPrompt: composed.displayPrompt,
                            badges: composed.badges,
                            queueId: item.id
                        )
                    }
                } else {
                    core.sendPromptWithMeta(
                        hostId: hid,
                        agentId: aid,
                        prompt: composed.wirePrompt,
                        displayPrompt: composed.displayPrompt,
                        badges: composed.badges
                    )
                }
                return composed
            }
            guard let self, self.core === core, !composed.isEmpty else { return }
            if busySnap {
                let key = "\(hid)::\(aid)"
                var queue = self.queuedPromptsByAgent[key] ?? []
                queue.append(item)
                self.queuedPromptsByAgent[key] = queue
                self.showToast("Queued /compact after current turn")
            } else {
                if self.selectedHostId == hid && aid == self.selectedAgentId {
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                }
                self.timelineChangedSubject.send((hostId: hid, agentId: aid))
                self.showToast("Compacting context…")
            }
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
            let result: ([ConversationSearchHit], UInt32, UInt32) = await Task.detached(priority: .userInitiated) {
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
            }.value
            guard let self, self.searchGeneration == generation, self.searchHostId == hostId,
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
        routerBusy = true
        let hostIds = hosts.map(\.hostId)
        Task { @MainActor [weak self] in
            let fetched: ([RouterHostCapabilities], [String: [ConnectedHostSummary]], [String: RouterStatusSnapshot], FfiPrimaryRouterSelection?) =
                await Task.detached(priority: .userInitiated) {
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
                }.value
            guard let self else { return }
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
            do {
                let updated: RouterStatusSnapshot = try await Task.detached(priority: .userInitiated) {
                    try core.updateRouterConfig(
                        hostId: hostId,
                        config: config,
                        externalWebhookSecret: webhookSecret,
                        activate: activate
                    )
                }.value
                guard let self else { return }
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
                self?.routerBusy = false
                self?.lastError = OrbitErrorFormatter.humanize(error)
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
            try await Task.detached(priority: .userInitiated) {
                try core.updateMeshPeer(hostId: hostId, registrationId: registrationId, label: label, enabled: enabled)
            }.value
            hapticLight()
            refreshRouterAndMesh()
            return true
        } catch {
            lastError = OrbitErrorFormatter.humanize(error)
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

// UniFFI emits these conformances on Swift 6 and newer. These snapshots are
// value-only records, including the nested fields carried between queues.
#if compiler(<6)
extension FfiFleetSidebar: @unchecked Sendable {}
extension FfiFleetSidebarRequest: @unchecked Sendable {}
extension FfiHostCard: @unchecked Sendable {}
extension FfiHostDetail: @unchecked Sendable {}
extension FfiSidebarConversation: @unchecked Sendable {}
extension FfiSidebarProjectGroup: @unchecked Sendable {}
extension FfiSidebarWorkspaceGroup: @unchecked Sendable {}
extension FfiWorkspaceOrganizeStatus: @unchecked Sendable {}
extension FfiWorkspaceSummary: @unchecked Sendable {}
#endif

// MARK: - Drawer presentation

public struct OrbitSidebarConversationRow: Equatable, Sendable {
    public enum StatusDot: Equatable, Sendable { case warning, danger, running, unread }

    public let conversation: FfiSidebarConversation
    public let modelLabel: String
    public let effortLabel: String?
    public let statusBadge: OrbitFormatters.CompactAgentStatusBadge?
    public let rightLabel: String
    public let isUnread: Bool
    public let isPinned: Bool
    public let isSelected: Bool
    public let hasUnsentDraft: Bool
    public let hostDisplayName: String?
    public let effectiveProjectRoot: String
    public let semanticHandle: String?
    public let avatarStatusDot: StatusDot?
    public let projectName: String
    public let projectId: String?
    public let workspaceId: String?
}

public struct OrbitSidebarDisplayRow: Identifiable, Equatable, Sendable {
    public enum Section: String, Sendable { case attention, pinned, projects, searchConversations, searchProjects, search }
    public enum Kind: Equatable, Sendable {
        case attentionRow(OrbitSidebarConversationRow)
        case sectionHeader(count: Int?)
        case emptyProjectBanner(isFiltered: Bool)
        case projectHeader(projectId: String, index: Int, total: Int, isCollapsed: Bool)
        case organizingProgress(FfiWorkspaceOrganizeStatus)
        case workspaceHeader(projectId: String, workspaceId: String, isCollapsed: Bool)
        case emptyWorkspacePlaceholder(projectId: String, workspaceId: String)
        case inboxHeader(projectId: String, agentIds: [String], isCollapsed: Bool)
        case sessionRow(OrbitSidebarConversationRow)
        case showMoreLess(projectId: String, hiddenCount: Int, isExpanded: Bool)
        case searchGlobalButton
        case searchEmptyState(query: String)
        case searchProjectRow(hostId: String, name: String, cwd: String, branch: String?, hostDisplayName: String?)
    }

    public let id: String
    public let section: Section
    public let kind: Kind
}

public struct OrbitProjectWorkspaceSplit: Equatable, Sendable {
    public let active: [FfiWorkspaceSummary]
    public let archived: [FfiWorkspaceSummary]
}

public struct OrbitSidebarHeaderStatus: Equatable, Sendable {
    public var hasAwaitingPermission = false
    public var awaitingCount = 0
    public var errorCount = 0
    public var hasForegroundRunning = false
    public var runningCount = 0
    public var hasUnreadSettled = false
    public var unreadCount = 0
    public var timerCount = 0
    public var activeThreadCount = 0
    public var soleMemberTitle: String? = nil
    public var hasActiveMember = false
}

public struct OrbitSidebarProjectHeaderMeta: Equatable, Sendable {
    public let hasCollapsedApproval: Bool
    public let hasCollapsedError: Bool
    public let hasCollapsedRunning: Bool
    public let hasCollapsedUnread: Bool
    public let hostProjectSortOrderKeys: [String]
    public let hostProjectIndex: Int
    let normalizedDirectoryKeys: Set<String>
}

struct OrbitSidebarProjectionSnapshot: Equatable, Sendable {
    var rows: [OrbitSidebarDisplayRow] = []
    var projectsById: [String: FfiSidebarProjectGroup] = [:]
    var projectWorkspacesByProjectId: [String: OrbitProjectWorkspaceSplit] = [:]
    var curatedActiveWorkspacesByProjectId: [String: [FfiSidebarWorkspaceGroup]] = [:]
    var projectsWithCuratedWorkspaces: Set<String> = []
    var workspacesByKey: [String: FfiSidebarWorkspaceGroup] = [:]
    var workspaceStatusByKey: [String: OrbitSidebarHeaderStatus] = [:]
    var projectHeaderMetaById: [String: OrbitSidebarProjectHeaderMeta] = [:]
}

@MainActor
public final class OrbitSidebarState: ObservableObject {
    @Published private(set) var snapshot = OrbitSidebarProjectionSnapshot()
    public var rows: [OrbitSidebarDisplayRow] { snapshot.rows }
    public var projectsById: [String: FfiSidebarProjectGroup] { snapshot.projectsById }
    public var projectWorkspacesByProjectId: [String: OrbitProjectWorkspaceSplit] { snapshot.projectWorkspacesByProjectId }
    var curatedActiveWorkspacesByProjectId: [String: [FfiSidebarWorkspaceGroup]] {
        snapshot.curatedActiveWorkspacesByProjectId
    }
    public var projectsWithCuratedWorkspaces: Set<String> { snapshot.projectsWithCuratedWorkspaces }
    var workspacesByKey: [String: FfiSidebarWorkspaceGroup] { snapshot.workspacesByKey }
    public var workspaceStatusByKey: [String: OrbitSidebarHeaderStatus] { snapshot.workspaceStatusByKey }
    public var projectHeaderMetaById: [String: OrbitSidebarProjectHeaderMeta] { snapshot.projectHeaderMetaById }

    public internal(set) var expandedMoreProjectIds: Set<String> = []
    public internal(set) var collapsedProjectIds: Set<String> = []
    public internal(set) var expandedWorkspaceIds: Set<String> = []
    public internal(set) var collapsedWorkspaceIds: Set<String> = []
    public internal(set) var collapsedInboxProjectIds: Set<String> = []
    @Published public internal(set) var drawerSearchQuery = ""

    public init() {}

    func applySnapshot(_ snapshot: OrbitSidebarProjectionSnapshot) {
        if self.snapshot != snapshot {
            self.snapshot = snapshot
        }
    }
}

struct OrbitSidebarProjectionBuilder: Sendable {
    let expandedMoreProjectIds: Set<String>
    let collapsedProjectIds: Set<String>
    let expandedWorkspaceIds: Set<String>
    let collapsedWorkspaceIds: Set<String>
    let collapsedInboxProjectIds: Set<String>
    let draftAgentKeys: Set<String>
    let threadManualOrder: [String: [String]]
    let useManualOrder: Bool

    static func workspaceKey(projectId: String, workspaceId: String) -> String {
        "\(projectId)::\(workspaceId)"
    }

    static func pathKey(_ hostId: String, _ path: String) -> String {
        "\(hostId)::\(OrbitPathLogic.normalizePath(path))"
    }

    private static func isConversationVisible(_ conv: FfiSidebarConversation) -> Bool {
        !conv.agent.isPersonalRouter
            && !OrbitWorkspaceNavigationLogic.isSubagentCard(
                parentAgentId: conv.agent.parentAgentId,
                sessionTierLabel: conv.agent.labels["orbit.session_tier"]
            )
    }

    private static func applyManualOrder(
        _ conversations: [FfiSidebarConversation],
        orderedIds: [String]?
    ) -> [FfiSidebarConversation] {
        guard let orderedIds, !orderedIds.isEmpty, conversations.count > 1 else {
            return conversations
        }
        var rank: [String: Int] = [:]
        rank.reserveCapacity(orderedIds.count)
        for (idx, id) in orderedIds.enumerated() where rank[id] == nil {
            rank[id] = idx
        }
        return conversations.enumerated().sorted { lhs, rhs in
            let lr = rank[lhs.element.agent.agentId] ?? Int.max
            let rr = rank[rhs.element.agent.agentId] ?? Int.max
            if lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func headerStatus(
        _ conversations: [FfiSidebarConversation],
        selectedHostId: String?,
        selectedAgentId: String?
    ) -> OrbitSidebarHeaderStatus {
        let visible = conversations.filter(isConversationVisible)
        var status = OrbitSidebarHeaderStatus()
        status.activeThreadCount = visible.count
        if visible.count == 1, let sole = visible.first {
            status.soleMemberTitle = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: sole.agent.title,
                handle: sole.agent.handle,
                fallback: ""
            )
        }
        for conversation in visible {
            let agent = conversation.agent
            let selected = conversation.hostId == selectedHostId && agent.agentId == selectedAgentId
            if selected { status.hasActiveMember = true }
            if agent.isAwaitingPermission {
                status.hasAwaitingPermission = true
                status.awaitingCount += 1
            }
            if agent.statusLabel == "Error" || agent.attentionLabel == "error" {
                status.errorCount += 1
            }
            let running = agent.isForegroundRunning || agent.isAsyncWorkRunning
            if running {
                status.hasForegroundRunning = true
                status.runningCount += 1
            }
            if agent.isTimerWaiting {
                status.timerCount += 1
            }
            let unreadSettled = !selected && !agent.isForegroundRunning && !agent.isAwaitingPermission
                && (agent.attentionLabel == "manual_unread"
                    || agent.attentionLabel == "error"
                    || (conversation.isUnread && !agent.isSessionInFlight))
            if unreadSettled {
                status.hasUnreadSettled = true
                status.unreadCount += 1
            }
        }
        return status
    }

    private struct ProjectMembership: Equatable {
        let projectId: String
        let hostId: String
        let roots: Set<String>
        let workspaceIds: Set<String>
    }
    func build(
        sidebar: FfiFleetSidebar?, hosts: [FfiHostCard], details: [String: FfiHostDetail],
        selectedHostId: String?, selectedAgentId: String?, query: String, isFiltered: Bool
    ) -> OrbitSidebarProjectionSnapshot {
        // C14: Keep home workspace if it has either conversations OR curated workspaces.
        let projects = (sidebar?.projects ?? []).filter {
            !($0.isHomeWorkspace && $0.conversations.isEmpty && $0.workspaces.isEmpty)
        }
        var snapshot = OrbitSidebarProjectionSnapshot()
        snapshot.projectsById = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        snapshot.projectWorkspacesByProjectId = workspaceIndex(projects: projects, details: details)
        let orderByHost = Dictionary(grouping: projects, by: \.hostId).mapValues { $0.map(\.sortOrderKey) }
        var nextIndexByHost: [String: Int] = [:]
        for project in projects {
            let curated = project.workspaces.filter { $0.isCurated || $0.isMultiAgent }
            if !curated.isEmpty {
                snapshot.projectsWithCuratedWorkspaces.insert(project.id)
                snapshot.curatedActiveWorkspacesByProjectId[project.id] = curated
            }
            for workspace in curated {
                let key = Self.workspaceKey(projectId: project.id, workspaceId: workspace.workspaceId)
                snapshot.workspacesByKey[key] = workspace
                snapshot.workspaceStatusByKey[key] = Self.headerStatus(
                    workspace.conversations,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId
                )
            }
            // C11: Respect server auto-expand when activeUnread filter is enabled.
            let collapsed = isFiltered ? project.isCollapsed : collapsedProjectIds.contains(project.id)
            let status = collapsed
                ? Self.headerStatus(
                    project.conversations,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId
                )
                : OrbitSidebarHeaderStatus()
            let index = nextIndexByHost[project.hostId, default: 0]
            nextIndexByHost[project.hostId] = index + 1
            snapshot.projectHeaderMetaById[project.id] = OrbitSidebarProjectHeaderMeta(
                hasCollapsedApproval: status.hasAwaitingPermission,
                hasCollapsedError: !status.hasAwaitingPermission && status.errorCount > 0,
                hasCollapsedRunning: !status.hasAwaitingPermission && status.errorCount == 0 && status.hasForegroundRunning,
                hasCollapsedUnread: !status.hasAwaitingPermission && status.errorCount == 0 && !status.hasForegroundRunning && status.hasUnreadSettled,
                hostProjectSortOrderKeys: orderByHost[project.hostId] ?? [],
                hostProjectIndex: index,
                normalizedDirectoryKeys: Set(project.directories.filter { !$0.isEmpty }.map { Self.pathKey(project.hostId, $0) })
            )
        }
        let rawNames = Dictionary(hosts.map { ($0.hostId, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let names = Dictionary(
            hosts.map { ($0.hostId, OrbitFormatters.compactHostLabel(for: $0, in: hosts)) },
            uniquingKeysWith: { first, _ in first }
        )
        let pinnedKeys = Set((sidebar?.pinnedConversations ?? []).map { sessionKey($0) })
        let projectsByRoot = Dictionary(projects.flatMap { project in
            ([project.primaryCwd] + project.directories).map { (Self.pathKey(project.hostId, $0), project) }
        }, uniquingKeysWith: { first, _ in first })
        var modelLabels: [OrbitDecisionSessionKey: String] = [:]
        var next: [OrbitSidebarDisplayRow] = []
        var seenRowIds = Set<String>()

        func append(_ section: OrbitSidebarDisplayRow.Section, _ id: String, _ kind: OrbitSidebarDisplayRow.Kind) {
            let fullId = "\(section.rawValue)::\(id)"
            // SwiftUI `List(.plain)` uses `UICollectionViewDiffableDataSource`, which throws
            // `NSInternalInconsistencyException` on duplicate item identifiers.
            guard seenRowIds.insert(fullId).inserted else { return }
            next.append(.init(id: fullId, section: section, kind: kind))
        }
        func isSelected(_ conv: FfiSidebarConversation) -> Bool {
            conv.hostId == selectedHostId && conv.agent.agentId == selectedAgentId
        }
        func isVisible(_ conv: FfiSidebarConversation) -> Bool {
            Self.isConversationVisible(conv)
        }
        func conversationRow(
            _ conv: FfiSidebarConversation, project: FfiSidebarProjectGroup?,
            workspaceId: String? = nil, inInbox: Bool = false, search: Bool = false
        ) -> OrbitSidebarConversationRow {
            let agent = conv.agent
            let selected = isSelected(conv)
            let running = agent.isForegroundRunning || agent.isAsyncWorkRunning
            let unread = !selected && !agent.isForegroundRunning && !agent.isAwaitingPermission
                && (agent.attentionLabel == "manual_unread" || agent.attentionLabel == "error"
                    || (conv.isUnread && !agent.isSessionInFlight))
            let badge = OrbitFormatters.compactAgentStatusSummary(for: agent)
            let key = sessionKey(conv)
            let model = modelLabels[key] ?? OrbitFormatters.compactAgentModelLabel(
                agent: agent, catalogs: details[conv.hostId]?.providerCatalogs ?? []
            )
            modelLabels[key] = model
            let handle = agent.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let semanticHandle = (workspaceId != nil || inInbox) && !handle.isEmpty
                && !OrbitFormatters.isGenericHarnessHandle(handle) ? (handle.hasPrefix("@") ? handle : "@\(handle)") : nil
            let dot: OrbitSidebarConversationRow.StatusDot?
            if agent.isAwaitingPermission { dot = .warning }
            else if badge?.isDanger == true { dot = .danger }
            else if running { dot = .running }
            else { dot = unread ? .unread : nil }
            let projectName = project?.name ?? OrbitFormatters.shortPath(agent.cwd)
            let hasUnsentDraft = !selected && draftAgentKeys.contains("\(conv.hostId)::\(agent.agentId)")
            return OrbitSidebarConversationRow(
                conversation: conv, modelLabel: model, effortLabel: agent.effort.map(OrbitFormatters.compactEffortLabel),
                statusBadge: badge, rightLabel: search && project != nil ? projectName :
                    (running ? "now" : OrbitFormatters.relativeUpdatedTime(rfc3339: agent.updatedAtRfc3339)),
                isUnread: unread, isPinned: conv.isPinned || pinnedKeys.contains(key), isSelected: selected,
                hasUnsentDraft: hasUnsentDraft,
                hostDisplayName: names[conv.hostId], effectiveProjectRoot: project?.primaryCwd ?? agent.cwd,
                semanticHandle: semanticHandle, avatarStatusDot: dot, projectName: projectName,
                projectId: project?.id, workspaceId: workspaceId
            )
        }
        func appendSession(
            _ section: OrbitSidebarDisplayRow.Section, _ conv: FfiSidebarConversation,
            project: FfiSidebarProjectGroup?, workspaceId: String? = nil, inInbox: Bool = false
        ) {
            let id = OrbitSidebarLogic.scopedRowId(
                section: section.rawValue, hostId: conv.hostId, agentId: conv.agent.agentId,
                containerId: workspaceId ?? project?.id
            )
            let row = conversationRow(conv, project: project, workspaceId: workspaceId, inInbox: inInbox,
                                      search: section == .searchConversations)
            append(section, id, section == .attention ? .attentionRow(row) : .sessionRow(row))
        }

        let attention = (sidebar?.needsAttention ?? []).filter { isVisible($0) || $0.agent.isAwaitingPermission }
        var pinnedSeen = Set(attention.map(sessionKey))
        let pinned = (sidebar?.pinnedConversations ?? []).filter { isVisible($0) && pinnedSeen.insert(sessionKey($0)).inserted }
        // C2: Deduplicate promoted Needs Attention & Pinned threads from project/workspace trees.
        let promotedKeys = Set(attention.map(sessionKey)).union(pinned.map(sessionKey))
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQuery.isEmpty {
            append(.search, "global", .searchGlobalButton)
            var seen = Set<OrbitDecisionSessionKey>()
            // C1: Trust Rust `fleetSidebarRequest` query matching directly (preserves `@host:`,
            // `@provider:`, multi-term, and title/handle/summary matching without client re-filtering).
            func addRustMatch(_ conv: FfiSidebarConversation, project: FfiSidebarProjectGroup?) {
                guard isVisible(conv), seen.insert(sessionKey(conv)).inserted else { return }
                if seen.count == 1 { append(.searchConversations, "header", .sectionHeader(count: nil)) }
                appendSession(.searchConversations, conv, project: project)
            }
            for conv in attention { addRustMatch(conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            for conv in pinned { addRustMatch(conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            for project in projects {
                for workspace in project.workspaces {
                    for conv in workspace.conversations { addRustMatch(conv, project: project) }
                }
                for conv in project.conversations + project.unclassifiedConversations {
                    addRustMatch(conv, project: project)
                }
            }
            var seenPaths = Set<String>()
            func addProject(id: String, host: String, name: String, cwd: String, branch: String?, trustRustMatch: Bool) {
                guard !cwd.isEmpty else { return }
                if !trustRustMatch {
                    guard OrbitSidebarLogic.matchesSearch(
                        query: cleanQuery, fields: [name, cwd, branch, names[host], rawNames[host]]
                    ) else { return }
                }
                guard seenPaths.insert(Self.pathKey(host, cwd)).inserted else { return }
                if seenPaths.count == 1 { append(.searchProjects, "header", .sectionHeader(count: nil)) }
                append(.searchProjects, id, .searchProjectRow(hostId: host, name: name, cwd: cwd, branch: branch, hostDisplayName: names[host]))
            }
            for project in projects {
                addProject(
                    id: project.id, host: project.hostId, name: project.name,
                    cwd: project.primaryCwd, branch: project.gitBranch, trustRustMatch: true
                )
            }
            for host in hosts {
                for repo in details[host.hostId]?.discoveredProjects ?? [] {
                    addProject(id: "repo::\(host.hostId)::\(repo.path)", host: host.hostId,
                               name: repo.name.isEmpty ? OrbitFormatters.shortPath(repo.path) : repo.name,
                               cwd: repo.path, branch: repo.gitBranch, trustRustMatch: false)
                }
            }
            if seen.isEmpty && seenPaths.isEmpty { append(.search, "empty", .searchEmptyState(query: cleanQuery)) }
        } else {
            if !attention.isEmpty {
                append(.attention, "header", .sectionHeader(count: attention.count))
                for conv in attention { appendSession(.attention, conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            }
            if !pinned.isEmpty {
                append(.pinned, "header", .sectionHeader(count: nil))
                for conv in pinned { appendSession(.pinned, conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            }
            if projects.isEmpty { append(.projects, "empty", .emptyProjectBanner(isFiltered: isFiltered)) }

            for (index, project) in projects.enumerated() {
                let collapsed = isFiltered ? project.isCollapsed : collapsedProjectIds.contains(project.id)
                append(.projects, "project::\(project.id)", .projectHeader(
                    projectId: project.id, index: index, total: projects.count, isCollapsed: collapsed
                ))
                guard !collapsed else { continue }
                let organize = details[project.hostId]?.workspaceOrganizeStatus
                let progress = organize?[project.primaryCwd] ?? organize?.first {
                    OrbitPathLogic.areCanonicalPathsEqual($0.key, project.primaryCwd)
                }?.value
                if let progress, progress.phase == .running {
                    append(.projects, "organize::\(project.id)", .organizingProgress(progress))
                }
                let curated = snapshot.curatedActiveWorkspacesByProjectId[project.id] ?? []
                for workspace in curated {
                    let workspaceKey = Self.workspaceKey(projectId: project.id, workspaceId: workspace.workspaceId)
                    // C6: Curated workspaces default to collapsed single rows (Desktop `#182` parity).
                    let isExpanded = OrbitWorkspaceNavigationLogic.isWorkspaceInlineExpanded(
                        workspaceId: workspace.workspaceId,
                        expandedWorkspaceIds: expandedWorkspaceIds,
                        isSearching: false,
                        isActiveUnreadFilter: isFiltered,
                        serverIsCollapsed: workspace.isCollapsed
                    )
                    append(.projects, "workspace::\(workspaceKey)", .workspaceHeader(
                        projectId: project.id, workspaceId: workspace.workspaceId, isCollapsed: !isExpanded
                    ))
                    guard isExpanded else { continue }
                    let wsManualScope = "ws:\(project.hostId)::\(workspace.workspaceId)"
                    let baseWorkspaceConversations = workspace.conversations
                        .filter { isVisible($0) && !promotedKeys.contains(sessionKey($0)) }
                    let conversations = useManualOrder
                        ? Self.applyManualOrder(baseWorkspaceConversations, orderedIds: threadManualOrder[wsManualScope])
                        : baseWorkspaceConversations
                    if conversations.isEmpty && workspace.conversations.filter(isVisible).isEmpty {
                        append(.projects, "workspace-empty::\(workspaceKey)",
                               .emptyWorkspacePlaceholder(projectId: project.id, workspaceId: workspace.workspaceId))
                    }
                    for conv in conversations {
                        appendSession(.projects, conv, project: project, workspaceId: workspace.workspaceId)
                    }
                }
                // C16: Render unclassified conversations flat beneath curated workspaces
                // (no legacy collapsible "Unassigned (N)" inbox wrapper).
                let projManualScope = "proj:\(project.hostId)::\(OrbitPathLogic.normalizePath(project.primaryCwd))"
                let rawUnfiled = (curated.isEmpty ? project.conversations : project.unclassifiedConversations)
                    .filter { isVisible($0) && !promotedKeys.contains(sessionKey($0)) }
                let conversations = useManualOrder
                    ? Self.applyManualOrder(rawUnfiled, orderedIds: threadManualOrder[projManualScope])
                    : rawUnfiled
                guard !conversations.isEmpty else { continue }
                let limit = 5
                let expanded = expandedMoreProjectIds.contains(project.id)
                    || (conversations.firstIndex(where: isSelected) ?? -1) >= limit
                for conv in conversations.prefix(expanded ? conversations.count : limit) {
                    appendSession(.projects, conv, project: project, inInbox: false)
                }
                if conversations.count > limit {
                    append(.projects, "more::\(project.id)", .showMoreLess(
                        projectId: project.id, hiddenCount: conversations.count - limit, isExpanded: expanded
                    ))
                }
            }
        }
        snapshot.rows = next
        return snapshot
    }

    private func sessionKey(_ conv: FfiSidebarConversation) -> OrbitDecisionSessionKey {
        OrbitDecisionSessionKey(hostId: conv.hostId, agentId: conv.agent.agentId)
    }

    private func workspaceIndex(
        projects: [FfiSidebarProjectGroup], details: [String: FfiHostDetail]
    ) -> [String: OrbitProjectWorkspaceSplit] {
        let membership = projects.map { project in
            ProjectMembership(
                projectId: project.id, hostId: project.hostId,
                roots: Set(project.directories + [project.primaryCwd]),
                workspaceIds: Set(project.workspaceIds + project.workspaces.map(\.workspaceId))
            )
        }
        var projectIdsByWorkspace: [String: Set<String>] = [:]
        var projectIdsByRoot: [String: Set<String>] = [:]
        var next: [String: (active: [FfiWorkspaceSummary], archived: [FfiWorkspaceSummary])] = [:]
        for project in membership {
            next[project.projectId] = ([], [])
            for workspaceId in project.workspaceIds {
                projectIdsByWorkspace["\(project.hostId)::\(workspaceId)", default: []].insert(project.projectId)
            }
            for path in project.roots where !path.isEmpty {
                projectIdsByRoot[Self.pathKey(project.hostId, path), default: []].insert(project.projectId)
            }
        }
        func index(_ items: [String: [FfiWorkspaceSummary]], archived: Bool) {
            for (hostId, workspaces) in items {
                for workspace in workspaces {
                    var ids = projectIdsByWorkspace["\(hostId)::\(workspace.workspaceId)"] ?? []
                    for path in [workspace.projectRoot, workspace.sourceCwd, workspace.cwd].compactMap({ $0 }) where !path.isEmpty {
                        ids.formUnion(projectIdsByRoot[Self.pathKey(hostId, path)] ?? [])
                    }
                    for id in ids {
                        if archived { next[id]?.archived.append(workspace) }
                        else { next[id]?.active.append(workspace) }
                    }
                }
            }
        }
        index(details.mapValues(\.workspaces), archived: false)
        index(details.mapValues(\.archivedWorkspaces), archived: true)
        return next.mapValues { OrbitProjectWorkspaceSplit(active: $0.active, archived: $0.archived) }
    }
}
