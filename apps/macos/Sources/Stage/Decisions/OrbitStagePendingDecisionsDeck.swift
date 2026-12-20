import AppKit
import Observation
import OrbitAppleDesign
import SwiftUI

// MARK: - Unified Pending Decisions Deck (< 1/N >, Escalated Subagents, Guardian, Safe Batch, Interactive Questions)

struct OrbitQuestionDraftState: Equatable {
    var selections: [Int: [String]] = [:]
    var customAnswers: [Int: String] = [:]
    var useCustom: [Int: Bool] = [:]

    mutating func toggleOption(_ option: String, at qIdx: Int, isMultiSelect: Bool) {
        var current = selections[qIdx] ?? []
        if !isMultiSelect {
            selections[qIdx] = [option]
            useCustom[qIdx] = false
        } else {
            if let existing = current.firstIndex(of: option) {
                current.remove(at: existing)
            } else {
                current.append(option)
            }
            selections[qIdx] = current
        }
    }

    mutating func updateCustom(_ value: String, at qIdx: Int, isMultiSelect: Bool) {
        customAnswers[qIdx] = value
        if !isMultiSelect {
            let hasText = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasText {
                selections[qIdx] = []
            }
            useCustom[qIdx] = hasText
        }
    }

    mutating func activateCustomIfNonEmpty(at qIdx: Int, isMultiSelect: Bool) {
        guard !isMultiSelect else { return }
        let trimmed = (customAnswers[qIdx] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selections[qIdx] = []
        useCustom[qIdx] = true
    }

    func resolveAnswers(for questions: [FfiQuestionItem]) -> [[String]] {
        questions.enumerated().map { idx, q in
            let custom = (customAnswers[idx] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = selections[idx] ?? []
            if !q.isMultiSelect {
                let customActive = useCustom[idx] ?? (chosen.isEmpty && !custom.isEmpty)
                if customActive && !custom.isEmpty {
                    return [custom]
                }
                return chosen
            }
            if !custom.isEmpty && !chosen.contains(custom) {
                return chosen + [custom]
            }
            return chosen
        }
    }
}

struct OrbitEscalatedSubagentContext: Equatable {
    let hostId: String
    let agentId: String
    let parentAgentId: String
    let title: String
    let avatarSeed: String
    let avatarAsset: OrbitSubagentAvatarAsset?
    let cwd: String
}

struct OrbitEscalatedSubagentPermission: Equatable {
    let subagent: OrbitEscalatedSubagentContext
    let item: FfiTimelineItem
}

enum OrbitUnifiedDecisionItem: Identifiable, Equatable {
    case permission(
        queueKey: String,
        sortGroup: Int,
        orderSeq: UInt64,
        targetHostId: String,
        targetAgentId: String,
        targetCwd: String,
        requestId: String,
        title: String,
        commandOrPath: String,
        detail: FfiToolCallDetail,
        allowedDecisions: [String],
        guardianAssessment: FfiGuardianAssessment?,
        planApproval: FfiPlanApprovalPayload?,
        diffFiles: [FfiDiffFile],
        subagent: OrbitEscalatedSubagentContext?
    )
    case question(
        queueKey: String,
        sortGroup: Int,
        orderSeq: UInt64,
        targetHostId: String,
        targetAgentId: String,
        requestId: String,
        questions: [FfiQuestionItem]
    )

    var id: String {
        switch self {
        case let .permission(queueKey, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return queueKey
        case let .question(queueKey, _, _, _, _, _, _):
            return queueKey
        }
    }

    var sortGroup: Int {
        switch self {
        case let .permission(_, sortGroup, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return sortGroup
        case let .question(_, sortGroup, _, _, _, _, _):
            return sortGroup
        }
    }

    var orderSeq: UInt64 {
        switch self {
        case let .permission(_, _, orderSeq, _, _, _, _, _, _, _, _, _, _, _, _):
            return orderSeq
        case let .question(_, _, orderSeq, _, _, _, _):
            return orderSeq
        }
    }
}

public struct OrbitMacStagePendingDecisionsDeck: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var stageStore: OrbitStageStore
    public let hostId: String
    public let agentId: String
    public var isInspectorSurface: Bool
    public var bottomSpacing: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var focusedQueueKey: String?
    @State private var fallbackIndex: Int = 0
    @State private var questionDrafts: [String: OrbitQuestionDraftState] = [:]
    @State private var fetchedChildPermissions: [OrbitEscalatedSubagentPermission] = []
    @State private var isBatchSubmitting: Bool = false
    @State private var shortcutState = OrbitDecisionShortcutState()
    @State private var shortcutMonitor = OrbitDecisionShortcutMonitorHolder()

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        stageStore: OrbitStageStore,
        hostId: String,
        agentId: String,
        isInspectorSurface: Bool = false,
        bottomSpacing: CGFloat = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.stageStore = stageStore
        self.hostId = hostId
        self.agentId = agentId
        self.isInspectorSurface = isInspectorSurface
        self.bottomSpacing = bottomSpacing
    }

    private var sessionCwd: String {
        if let cwd = stageStore.agentCard?.cwd, !cwd.isEmpty {
            return cwd
        }
        return store.activeCwd
    }

    /// Recursively collects non-archived descendant subagents awaiting permission across all hosts (depth <= 8).
    /// Short-circuits in O(1) when fleet has zero pending approvals OR when this session has no subagents (`P2-PERF-05`).
    private func computeAwaitingDescendantSubagents() -> [OrbitEscalatedSubagentContext] {
        guard store.fleet.totalPendingApprovals > 0 else {
            return []
        }
        let sessionMayHaveSubagents = stageStore.agentCard?.hasRunningSubagents == true
            || !(stageStore.insights?.subagents.isEmpty ?? true)
            || !stageStore.subagentBearingTurnKeys.isEmpty
            || !fetchedChildPermissions.isEmpty
        guard sessionMayHaveSubagents else {
            return []
        }

        let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
        let allSubagents = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: hostId,
            parentAgentId: agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: stageStore.insights?.subagents ?? []
        )
        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(allSubagents)
        var avatarsByCompositeKey: [String: OrbitSubagentAvatarAsset] = [:]
        avatarsByCompositeKey.reserveCapacity(allSubagents.count)
        for item in allSubagents {
            if let asset = avatarsById[item.id] {
                avatarsByCompositeKey[item.id] = asset
                if let childId = item.childAgentId, !childId.isEmpty {
                    avatarsByCompositeKey["\(item.hostId)::\(childId)"] = asset
                }
            }
        }

        var descendants: [OrbitEscalatedSubagentContext] = []
        var visited: Set<String> = ["\(hostId)::\(agentId)"]
        var frontier: [(hostId: String, agentId: String)] = [(hostId, agentId)]

        for _ in 0..<OrbitSubagentTreeLogic.maxLineageDepth {
            guard !frontier.isEmpty else { break }
            var nextFrontier: [(hostId: String, agentId: String)] = []
            for parent in frontier {
                for (hid, detail) in store.fleet.hostDetailsById {
                    for agent in detail.agents where agent.archivedAtRfc3339 == nil {
                        guard agent.parentAgentId == parent.agentId else { continue }
                        let resolvedParentHost = (agent.parentHostId?.isEmpty == false ? agent.parentHostId! : hid)
                        guard resolvedParentHost == parent.hostId else { continue }
                        let compositeKey = "\(hid)::\(agent.agentId)"
                        guard visited.insert(compositeKey).inserted else { continue }
                        nextFrontier.append((hid, agent.agentId))
                        if agent.isAwaitingPermission {
                            let resolvedTitle = agent.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? (agent.handle ?? agent.agentId)
                                : agent.title
                            descendants.append(
                                OrbitEscalatedSubagentContext(
                                    hostId: hid,
                                    agentId: agent.agentId,
                                    parentAgentId: agent.parentAgentId ?? parent.agentId,
                                    title: resolvedTitle,
                                    avatarSeed: agent.agentId,
                                    avatarAsset: avatarsByCompositeKey[compositeKey],
                                    cwd: agent.cwd.isEmpty ? sessionCwd : agent.cwd
                                )
                            )
                        }
                    }
                }
            }
            frontier = nextFrontier
        }

        return descendants.sorted { $0.agentId < $1.agentId }
    }

    private func awaitingSubagentsTaskKey(for subagents: [OrbitEscalatedSubagentContext]) -> String {
        guard !subagents.isEmpty else { return "" }
        return subagents
            .map { sub in
                let latest = store.fleet.hostDetailsById[sub.hostId]?.agents
                    .first(where: { $0.agentId == sub.agentId })?.latestSeq ?? 0
                return "\(sub.hostId)::\(sub.agentId)::\(latest)"
            }
            .joined(separator: "|")
    }

    private var primaryPlanApproval: (requestId: String, title: String, payload: FfiPlanApprovalPayload, allowedDecisions: [String])? {
        if let pending = stageStore.pendingPlanApproval {
            let matchingPermDecisions: [String] = stageStore.pendingPermissions.compactMap { item in
                if case let .permissionRequest(_, reqId, _, _, _, allowed, _, _, _, _, _) = item,
                   reqId == pending.requestId {
                    return allowed
                }
                return nil
            }.first ?? ["allow", "deny"]
            let payload = FfiPlanApprovalPayload(
                planMarkdown: pending.planMarkdown,
                planTitle: pending.planTitle,
                planFilePath: pending.planFilePath,
                summary: pending.summary,
                planFileBacked: !(pending.planFilePath?.isEmpty ?? true),
                allowedPrompts: pending.allowedPrompts,
                source: pending.source
            )
            return (pending.requestId, pending.title, payload, matchingPermDecisions)
        }
        for item in stageStore.pendingPermissions {
            if case let .permissionRequest(_, reqId, title, _, _, allowed, resolved, _, planPayload, _, _) = item,
               resolved == nil,
               let planPayload {
                return (reqId, title, planPayload, allowed)
            }
        }
        return nil
    }

    private func buildUnifiedQueue(
        awaitingSubagents: [OrbitEscalatedSubagentContext]
    ) -> [OrbitUnifiedDecisionItem] {
        var items: [OrbitUnifiedDecisionItem] = []
        var seen = Set<String>()
        let activePlanReqId = primaryPlanApproval?.requestId

        // 1. Parent session non-plan pending permissions
        for item in stageStore.pendingPermissions {
            if case let .permissionRequest(seq, reqId, title, cmdOrPath, detail, allowed, resolved, guardian, planPayload, diffFiles, _) = item,
               resolved == nil {
                if reqId == activePlanReqId || planPayload != nil {
                    continue
                }
                let key = "perm:\(hostId):\(agentId):\(reqId)"
                guard seen.insert(key).inserted else { continue }
                items.append(
                    .permission(
                        queueKey: key,
                        sortGroup: 0,
                        orderSeq: seq,
                        targetHostId: hostId,
                        targetAgentId: agentId,
                        targetCwd: sessionCwd,
                        requestId: reqId,
                        title: title,
                        commandOrPath: cmdOrPath,
                        detail: detail,
                        allowedDecisions: allowed,
                        guardianAssessment: guardian,
                        planApproval: nil,
                        diffFiles: diffFiles,
                        subagent: nil
                    )
                )
            }
        }

        // 2. Parent session pending questions
        for item in stageStore.pendingQuestions {
            if case let .questionRequest(seq, reqId, questions, resolvedAnswers, _) = item,
               resolvedAnswers == nil,
               !questions.isEmpty {
                let key = "question:\(hostId):\(agentId):\(reqId)"
                guard seen.insert(key).inserted else { continue }
                items.append(
                    .question(
                        queueKey: key,
                        sortGroup: 0,
                        orderSeq: seq,
                        targetHostId: hostId,
                        targetAgentId: agentId,
                        requestId: reqId,
                        questions: questions
                    )
                )
            }
        }

        // 3. Escalated child subagent permissions (pooled first, then off-main fetched)
        if !awaitingSubagents.isEmpty {
            let awaitingSet = Set(awaitingSubagents.map { "\($0.hostId)::\($0.agentId)" })
            var combinedChildPerms: [OrbitEscalatedSubagentPermission] = []

            for sub in awaitingSubagents {
                let scope = OrbitSessionScopeKey(hostId: sub.hostId, agentId: sub.agentId)
                if let pooled = store.stagePool.existingStoreUntracked(for: scope), !pooled.pendingPermissions.isEmpty {
                    for item in pooled.pendingPermissions {
                        combinedChildPerms.append(OrbitEscalatedSubagentPermission(subagent: sub, item: item))
                    }
                }
            }
            for fetched in fetchedChildPermissions where awaitingSet.contains("\(fetched.subagent.hostId)::\(fetched.subagent.agentId)") {
                combinedChildPerms.append(fetched)
            }

            for entry in combinedChildPerms {
                if case let .permissionRequest(seq, reqId, title, cmdOrPath, detail, allowed, resolved, guardian, planPayload, diffFiles, _) = entry.item,
                   resolved == nil {
                    let key = "subperm:\(entry.subagent.hostId):\(entry.subagent.agentId):\(reqId)"
                    guard seen.insert(key).inserted else { continue }
                    items.append(
                        .permission(
                            queueKey: key,
                            sortGroup: 1,
                            orderSeq: seq,
                            targetHostId: entry.subagent.hostId,
                            targetAgentId: entry.subagent.agentId,
                            targetCwd: entry.subagent.cwd,
                            requestId: reqId,
                            title: title,
                            commandOrPath: cmdOrPath,
                            detail: detail,
                            allowedDecisions: allowed,
                            guardianAssessment: guardian,
                            planApproval: planPayload,
                            diffFiles: diffFiles,
                            subagent: entry.subagent
                        )
                    )
                }
            }
        }

        items.sort { lhs, rhs in
            if lhs.sortGroup != rhs.sortGroup {
                return lhs.sortGroup < rhs.sortGroup
            }
            if lhs.orderSeq != rhs.orderSeq {
                return lhs.orderSeq < rhs.orderSeq
            }
            return lhs.id < rhs.id
        }
        return items
    }

    private func computeSafeBatchCandidates(from queue: [OrbitUnifiedDecisionItem]) -> [OrbitBatchApprovalCandidate] {
        var candidates: [OrbitBatchApprovalCandidate] = []
        for entry in queue {
            switch entry {
            case .question:
                continue
            case let .permission(_, _, _, targetHostId, targetAgentId, _, reqId, title, cmdOrPath, detail, allowed, guardian, planPayload, _, _):
                if planPayload != nil { continue }
                if let guardian {
                    if guardian.riskLevel == .high || guardian.riskLevel == .critical { continue }
                    if guardian.decision == .requireHuman || guardian.decision == .autoDeny { continue }
                }
                let toolName = OrbitMacAppStore.extractToolName(from: detail)
                let argumentsJson: String? = {
                    if case let .generic(_, argsJson) = detail { return argsJson }
                    return nil
                }()
                candidates.append(
                    OrbitBatchApprovalCandidate(
                        hostId: targetHostId,
                        agentId: targetAgentId,
                        requestId: reqId,
                        title: title,
                        commandOrPath: cmdOrPath,
                        toolName: toolName,
                        argumentsJson: argumentsJson,
                        allowedDecisions: allowed,
                        isQuestion: false
                    )
                )
            }
        }
        return OrbitBatchApprovalLogic.selectSafeBatchPermissions(candidates)
    }

    private func resolvedActiveIndex(for queue: [OrbitUnifiedDecisionItem]) -> Int {
        guard !queue.isEmpty else { return 0 }
        if let focused = focusedQueueKey, let idx = queue.firstIndex(where: { $0.id == focused }) {
            return idx
        }
        return min(max(0, fallbackIndex), queue.count - 1)
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let awaitingSubagents = computeAwaitingDescendantSubagents()
        let taskKey = awaitingSubagentsTaskKey(for: awaitingSubagents)
        let plan = primaryPlanApproval
        let queue = buildUnifiedQueue(awaitingSubagents: awaitingSubagents)
        let activeIdx = resolvedActiveIndex(for: queue)
        let activeItem = queue.indices.contains(activeIdx) ? queue[activeIdx] : nil
        let safeBatch = computeSafeBatchCandidates(from: queue)
        let hasAnyActiveCard = (plan != nil) || (activeItem != nil)

        let _ = configureDeckShortcuts(
            hasPlan: plan != nil,
            queue: queue,
            activeIdx: activeIdx,
            activeItem: activeItem
        )

        Group {
            if hasAnyActiveCard {
                OrbitLiquidGlassGroup(spacing: 8) {
                    VStack(spacing: 8) {
                        if let plan {
                            OrbitMacEditablePlanApprovalCard(
                                store: store,
                                preferences: preferences,
                                requestId: plan.requestId,
                                title: plan.title,
                                planPayload: plan.payload,
                                allowedDecisions: plan.allowedDecisions,
                                hostId: hostId,
                                agentId: agentId,
                                externalShortcutState: shortcutState
                            )
                            .id("plan:\(hostId):\(agentId):\(plan.requestId)")
                        }

                        if let activeItem {
                            Group {
                                switch activeItem {
                                case let .permission(queueKey, _, _, targetHostId, targetAgentId, targetCwd, requestId, title, commandOrPath, detail, allowedDecisions, guardianAssessment, planApproval, diffFiles, subagent):
                                    OrbitDecisionPermissionCard(
                                        store: store,
                                        preferences: preferences,
                                        targetHostId: targetHostId,
                                        targetAgentId: targetAgentId,
                                        targetCwd: targetCwd,
                                        requestId: requestId,
                                        title: title,
                                        commandOrPath: commandOrPath,
                                        detail: detail,
                                        allowedDecisions: allowedDecisions,
                                        guardianAssessment: guardianAssessment,
                                        isPlanApproval: planApproval != nil,
                                        diffFiles: diffFiles,
                                        subagent: subagent,
                                        queueIndex: activeIdx,
                                        queueTotal: queue.count,
                                        safeBatchCount: safeBatch.count,
                                        isBatchSubmitting: isBatchSubmitting,
                                        shortcutState: shortcutState,
                                        onStepPrev: { stepQueue(-1, queue: queue, currentIndex: activeIdx) },
                                        onStepNext: { stepQueue(1, queue: queue, currentIndex: activeIdx) },
                                        onApproveSafeBatch: { approveSafeBatch(safeBatch) }
                                    )
                                    .id(queueKey)

                                case let .question(queueKey, _, _, targetHostId, targetAgentId, requestId, questions):
                                    OrbitDecisionQuestionCard(
                                        store: store,
                                        targetHostId: targetHostId,
                                        targetAgentId: targetAgentId,
                                        requestId: requestId,
                                        questions: questions,
                                        draft: Binding(
                                            get: { questionDrafts[queueKey] ?? OrbitQuestionDraftState() },
                                            set: { questionDrafts[queueKey] = $0 }
                                        ),
                                        queueIndex: activeIdx,
                                        queueTotal: queue.count,
                                        hasPrimaryPlanApproval: plan != nil,
                                        shortcutState: shortcutState,
                                        onStepPrev: { stepQueue(-1, queue: queue, currentIndex: activeIdx) },
                                        onStepNext: { stepQueue(1, queue: queue, currentIndex: activeIdx) },
                                        onSubmitted: {
                                            questionDrafts.removeValue(forKey: queueKey)
                                        }
                                    )
                                    .id(queueKey)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, bottomSpacing)
            }
        }
        .background(
            OrbitDecisionShortcutAnchor(
                state: shortcutState,
                monitorHolder: shortcutMonitor,
                isEnabled: hasAnyActiveCard
            )
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        )
        .environment(\.orbitPalette, palette)
        .onChange(of: queue.map(\.id)) { _, activeKeys in
            let validSet = Set(activeKeys)
            questionDrafts = questionDrafts.filter { validSet.contains($0.key) }
            if let focused = focusedQueueKey, !validSet.contains(focused) {
                focusedQueueKey = activeKeys.indices.contains(fallbackIndex)
                    ? activeKeys[fallbackIndex]
                    : activeKeys.last
            }
        }
        .onDisappear {
            shortcutMonitor.stop()
        }
        .task(id: taskKey) {
            guard !awaitingSubagents.isEmpty else {
                if !fetchedChildPermissions.isEmpty {
                    fetchedChildPermissions = []
                }
                return
            }
            var loaded: [OrbitEscalatedSubagentPermission] = []
            for sub in awaitingSubagents {
                guard !Task.isCancelled else { return }
                let scope = OrbitSessionScopeKey(hostId: sub.hostId, agentId: sub.agentId)
                if let pooled = store.stagePool.existingStoreUntracked(for: scope), !pooled.pendingPermissions.isEmpty {
                    continue
                }
                let perms = await store.fetchPendingPermissionsForSubagent(hostId: sub.hostId, agentId: sub.agentId)
                for p in perms {
                    loaded.append(OrbitEscalatedSubagentPermission(subagent: sub, item: p))
                }
            }
            guard !Task.isCancelled else { return }
            fetchedChildPermissions = loaded
        }
    }

    private func configureDeckShortcuts(
        hasPlan: Bool,
        queue: [OrbitUnifiedDecisionItem],
        activeIdx: Int,
        activeItem: OrbitUnifiedDecisionItem?
    ) {
        shortcutState.store = store
        shortcutState.hostId = hostId
        shortcutState.agentId = agentId
        shortcutState.isInspectorSurface = isInspectorSurface
        shortcutState.hasPrimaryPlanApproval = hasPlan
        if !hasPlan {
            shortcutState.onPlanApprove = nil
        }
        shortcutState.queueTotal = queue.count
        if queue.count > 1 {
            shortcutState.onStepPrev = { stepQueue(-1, queue: queue, currentIndex: activeIdx) }
            shortcutState.onStepNext = { stepQueue(1, queue: queue, currentIndex: activeIdx) }
        } else {
            shortcutState.onStepPrev = nil
            shortcutState.onStepNext = nil
        }
        switch activeItem {
        case .permission:
            shortcutState.singleQuestionOptions = []
            shortcutState.onQuestionToggleOption = nil
            shortcutState.onQuestionSubmit = nil
        case .question:
            shortcutState.onPermissionAllow = nil
            shortcutState.onPermissionAlways = nil
            shortcutState.onPermissionDeny = nil
        case nil:
            shortcutState.onPermissionAllow = nil
            shortcutState.onPermissionAlways = nil
            shortcutState.onPermissionDeny = nil
            shortcutState.singleQuestionOptions = []
            shortcutState.onQuestionToggleOption = nil
            shortcutState.onQuestionSubmit = nil
        }
    }

    private func stepQueue(_ delta: Int, queue: [OrbitUnifiedDecisionItem], currentIndex: Int) {
        guard queue.count > 1 else { return }
        let nextIdx = (currentIndex + delta + queue.count) % queue.count
        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
            fallbackIndex = nextIdx
            focusedQueueKey = queue[nextIdx].id
        }
    }

    private func approveSafeBatch(_ candidates: [OrbitBatchApprovalCandidate]) {
        guard !isBatchSubmitting, candidates.count >= 2 else { return }
        isBatchSubmitting = true

        var groupedByHost: [String: [FfiPermissionRequestId]] = [:]
        for cand in candidates {
            groupedByHost[cand.hostId, default: []].append(
                FfiPermissionRequestId(agentId: cand.agentId, permissionRequestId: cand.requestId)
            )
        }

        Task { @MainActor in
            for (targetHostId, reqItems) in groupedByHost {
                await store.resolvePermissionsBatchSafe(
                    hostId: targetHostId,
                    items: reqItems,
                    decision: "allow"
                )
            }
            isBatchSubmitting = false
        }
    }
}

// MARK: - Shared Stepper, Shortcut Cap, and Inline Diff Preview Primitives

struct OrbitDecisionQueueStepper: View {
    let activeIndex: Int
    let total: Int
    let onPrev: () -> Void
    let onNext: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        if total > 1 {
            HStack(spacing: 2) {
                Button(action: onPrev) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.fgSecondary)
                .help("\(OrbitL10n.tr("Previous decision")) (⌘[)")

                Text("\(activeIndex + 1)/\(total)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 3)

                Button(action: onNext) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.fgSecondary)
                .help("\(OrbitL10n.tr("Next decision")) (⌘])")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(palette.subtleFill, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
        }
    }
}

struct OrbitDecisionShortcutBadge: View {
    let keys: String
    var inverted: Bool = false

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        Text(keys)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(inverted ? palette.onPrimary.opacity(0.88) : palette.fgMuted)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                inverted ? palette.onPrimary.opacity(0.18) : palette.subtleFill,
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
    }
}

struct OrbitDecisionInlineDiffView: View {
    let lines: [FfiDiffLine]
    let codeFontSize: CGFloat
    var maxHeight: CGFloat = 210
    var maxLines: Int = 120

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let integerFontSize = round(codeFontSize)
        let (visibleLines, remaining): ([FfiDiffLine], Int) = {
            var collected: [FfiDiffLine] = []
            collected.reserveCapacity(min(maxLines, lines.count))
            var extra = 0
            for line in lines where line.kind != .meta {
                if collected.count < maxLines {
                    collected.append(line)
                } else {
                    extra += 1
                }
            }
            return (collected, extra)
        }()

        VStack(alignment: .leading, spacing: 0) {
            ScrollView([.vertical, .horizontal], showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleLines.indices, id: \.self) { idx in
                        let line = visibleLines[idx]
                        HStack(spacing: 6) {
                            if line.kind != .hunkHeader {
                                Text(line.oldLine.map(String.init) ?? "")
                                    .frame(width: 28, alignment: .trailing)
                                    .foregroundStyle(palette.fgFaint)
                                Text(line.newLine.map(String.init) ?? "")
                                    .frame(width: 28, alignment: .trailing)
                                    .foregroundStyle(palette.fgFaint)
                            }
                            Text(prefix(for: line.kind))
                                .foregroundStyle(foreground(for: line.kind).opacity(0.75))
                                .frame(width: 10, alignment: .leading)
                            Text(line.content)
                                .foregroundStyle(foreground(for: line.kind))
                        }
                        .font(.system(size: integerFontSize, design: .monospaced).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, line.kind == .hunkHeader ? 3 : 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line.kind))
                    }
                }
                .textSelection(.enabled)
            }
            .frame(maxHeight: maxHeight)

            if remaining > 0 {
                OrbitMacHairline()
                Text(OrbitL10n.fmt("%d more diff line(s)", remaining))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func prefix(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .context, .meta: return " "
        }
    }

    private func foreground(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.fgMuted
        case .context, .meta: return palette.fgPrimary.opacity(0.88)
        }
    }

    private func background(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added.opacity(0.11)
        case .removed: return palette.removed.opacity(0.11)
        case .hunkHeader: return palette.subtleFill.opacity(0.6)
        case .context, .meta: return .clear
        }
    }
}
