import Combine
import SwiftUI

/// Persistent publisher bag so `StickyDecisionDock` observes ONLY coarse `decisionDockVersion`
/// instead of 30Hz streaming `OrbitStageStreamState.objectWillChange`.
@MainActor
private final class DecisionDockVersionObserver: ObservableObject {
    let decisionDockVersion: AnyPublisher<UInt64, Never>

    init(stageState: OrbitStageStreamState) {
        self.decisionDockVersion = stageState.$decisionDockVersion
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

private enum StickyDecisionQueueEntry: Identifiable {
    case permission(FfiTimelineItem)
    case question(FfiTimelineItem)
    case planApproval(FfiPendingPlanApproval)

    var id: String {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item { return "perm::\(rid)" }
            return "perm::\(seq)"
        case let .question(item):
            if case let .questionRequest(_, rid, _, _, _) = item { return "q::\(rid)" }
            return "q::\(seq)"
        case let .planApproval(plan):
            return "plan::\(plan.requestId)"
        }
    }

    var seq: UInt64 {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _) = item { return seq }
            return 0
        case let .question(item):
            if case let .questionRequest(seq, _, _, _, _) = item { return seq }
            return 0
        case let .planApproval(plan):
            return plan.seq
        }
    }

    var requestId: String? {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item { return rid }
            return nil
        case let .question(item):
            if case let .questionRequest(_, rid, _, _, _) = item { return rid }
            return nil
        case let .planApproval(plan):
            return plan.requestId
        }
    }
}

struct StickyDecisionDock: View {
    @ObservedObject var store: OrbitIosStore
    private let stageState: OrbitStageStreamState
    @StateObject private var versionObserver: DecisionDockVersionObserver
    let availableHeight: CGFloat
    @Binding var isPlanEditorPresented: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var observedDecisionDockVersion: UInt64 = 0
    @State private var focusedIndex: Int = 0
    @State private var submittingRequestIds: Set<String> = []
    @State private var isTransitionGuarded: Bool = false
    @State private var transitionGuardTask: Task<Void, Never>? = nil
    @State private var safetyUnlockTasks: [String: Task<Void, Never>] = [:]

    private static let transitionGuardNanoseconds: UInt64 = 350_000_000
    private static let safetyUnlockNanoseconds: UInt64 = 4_000_000_000

    init(
        store: OrbitIosStore, availableHeight: CGFloat, isPlanEditorPresented: Binding<Bool>
    ) {
        self.store = store
        self.availableHeight = availableHeight
        self._isPlanEditorPresented = isPlanEditorPresented
        self.stageState = store.stageState
        self._versionObserver = StateObject(wrappedValue: DecisionDockVersionObserver(stageState: store.stageState))
    }

    private var pendingPermissions: [FfiTimelineItem] {
        let live = stageState.agentStage?.pendingPermissions ?? []
        return live.isEmpty ? store.demoPendingPermissions : live
    }

    private var pendingQuestions: [FfiTimelineItem] {
        let live = stageState.agentStage?.pendingQuestions ?? []
        return live.isEmpty ? store.demoPendingQuestions : live
    }

    private var pendingSubagentApprovals: [FfiAgentCard] {
        guard !store.isDraftNewSession else { return [] }
        return store.activePendingSubagentApprovals
    }

    @MainActor
    static func hasContent(store: OrbitIosStore) -> Bool {
        let stage = store.stageState.agentStage
        if !(stage?.pendingPermissions.isEmpty ?? true) || !(stage?.pendingQuestions.isEmpty ?? true)
            || store.stageState.pendingPlanApproval != nil
            || !store.demoPendingPermissions.isEmpty || !store.demoPendingQuestions.isEmpty {
            return true
        }
        guard !store.isDraftNewSession else { return false }
        return !store.activePendingSubagentApprovals.isEmpty
    }

    private func buildCombinedQueue(
        permissions: [FfiTimelineItem],
        questions: [FfiTimelineItem],
        pendingPlan: FfiPendingPlanApproval?
    ) -> [StickyDecisionQueueEntry] {
        var entries: [StickyDecisionQueueEntry] = []
        entries.reserveCapacity(permissions.count + questions.count + (pendingPlan == nil ? 0 : 1))
        var existingPermissionRequestIds: Set<String> = []

        for item in permissions {
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item {
                existingPermissionRequestIds.insert(rid)
            }
            entries.append(.permission(item))
        }
        for item in questions {
            entries.append(.question(item))
        }
        if let plan = pendingPlan,
           !existingPermissionRequestIds.contains(plan.requestId) {
            entries.append(.planApproval(plan))
        }
        if entries.count > 1 {
            entries.sort { $0.seq < $1.seq }
        }
        return entries
    }

    private func buildSafeBatchCandidates(
        permissions: [FfiTimelineItem],
        hostId: String?,
        agentId: String?
    ) -> [OrbitGlobalPendingDecision] {
        guard permissions.count >= 2 else { return [] }
        if let stageHost = stageState.agentStage?.hostId,
           !stageHost.isEmpty,
           stageHost != store.selectedHostId {
            return []
        }
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty,
              hid == store.selectedHostId,
              let aid = agentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !aid.isEmpty else {
            return []
        }
        let matchedHost = store.hosts.first(where: { $0.hostId == hid })
        let hostName = matchedHost.map { OrbitFormatters.compactHostLabel(for: $0, in: store.hosts) } ?? hid
        let agentTitle = stageState.agentStage?.agent?.title
            ?? store.detail(forHostId: hid)?.agents.first(where: { $0.agentId == aid })?.title
            ?? store.activeAgent?.title
            ?? OrbitL10n.tr("Agent")
        return permissions.compactMap { item -> OrbitGlobalPendingDecision? in
            guard case let .permissionRequest(_, rid, title, cmdOrPath, detail, allowed, _, _, planApproval, _, _) = item else { return nil }
            let (toolName, argsJson): (String?, String?) = {
                if case let .generic(tn, args) = detail { return (tn, args) }
                return (nil, nil)
            }()
            let isPlan = planApproval != nil || OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: title,
                commandOrPath: cmdOrPath,
                toolName: toolName,
                argumentsJson: argsJson
            )
            let risk = OrbitBatchApprovalLogic.assessRisk(title: title, commandOrPath: cmdOrPath, toolName: toolName)
            let decision = OrbitGlobalPendingDecision(
                id: "\(hid)::\(aid)::\(rid)",
                hostId: hid,
                hostName: hostName,
                agentId: aid,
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
            )
            return decision.isSafeForBatchAllow ? decision : nil
        }
    }

    var body: some View {
        let _ = observedDecisionDockVersion
        let permissions = pendingPermissions
        let questions = pendingQuestions
        let subagentApprovals = pendingSubagentApprovals
        let hasPendingApprovals = !subagentApprovals.isEmpty
        let queue = buildCombinedQueue(
            permissions: permissions,
            questions: questions,
            pendingPlan: stageState.pendingPlanApproval
        )
        let queueIds = queue.map(\.id)
        let hasDecisionQueue = !queue.isEmpty
        let hostId = stageState.agentStage?.hostId ?? store.selectedHostId
        let agentId = stageState.agentStage?.agent?.agentId ?? store.selectedAgentId
        let scopeKey = "\(hostId ?? "")::\(agentId ?? "")"
        let heightBudget = availableHeight

        // Background activity summaries (running subagents, background tasks, timers, standalone goal)
        // live inline at the bottom of the message stream (`StageActivityWaveView`) matching Desktop.
        let hasAnyDockContent = hasPendingApprovals || hasDecisionQueue
        let estimatedPendingHeight: CGFloat = hasPendingApprovals
            ? CGFloat(min(subagentApprovals.count, 3)) * 52 + 8
            : 0
        let estimatedDecisionHeight: CGFloat = hasDecisionQueue ? 188 : 0
        let estimatedTotalDockHeight = min(
            heightBudget,
            max(48, estimatedPendingHeight + estimatedDecisionHeight + OrbitSpacing.xs * 2)
        )

        return VStack(spacing: 0) {
            if hasAnyDockContent {
                let batchCandidates = hasDecisionQueue
                    ? buildSafeBatchCandidates(
                        permissions: permissions,
                        hostId: hostId,
                        agentId: agentId
                    )
                    : []
                let showBatchApprove = batchCandidates.count >= 2

                OrbitBoundedDockScroll(maxHeight: heightBudget, estimatedHeight: estimatedTotalDockHeight) {
                    VStack(spacing: OrbitSpacing.xs) {
                        // 1. ALWAYS surface awaiting-permission subagents immediately (even while foreground streams, H-20)
                        // Render directly inside the outer bounded scroll (avoid nested ScrollView gesture/clipping fights).
                        if hasPendingApprovals {
                            AwaitingSubagentPermissionsStrip(
                                pendingChildren: subagentApprovals,
                                onInspect: { child in
                                    OrbitHaptics.trigger(.light)
                                    let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                                    store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                                        hostId: childHostId,
                                        parentHostId: store.selectedHostId,
                                        parentAgentId: store.selectedAgentId ?? "",
                                        childAgentId: child.agentId,
                                        title: child.title.isEmpty ? OrbitL10n.tr("Subagent") : child.title
                                    )
                                },
                                onOpen: { child in
                                    OrbitHaptics.trigger(.light)
                                    if let hid = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId {
                                        store.selectAgent(hostId: hid, agentId: child.agentId)
                                    }
                                }
                            )
                        }

                        // 2. Pending permissions, clarifying questions, and Wave 0 pending plan approvals
                        if hasDecisionQueue {
                            let currentIdx = min(max(focusedIndex, 0), queue.count - 1)
                            let currentEntry = queue[currentIdx]
                            let totalCount = queue.count
                            let cardViewportBudget = max(
                                0,
                                heightBudget
                                    - OrbitSpacing.xs
                                    - OrbitDockMetrics.cardShadowClearanceBottom
                                    - (hasPendingApprovals ? heightBudget * 0.30 + OrbitSpacing.xs : 0)
                                    - (showBatchApprove ? OrbitSpacing.hitTarget + OrbitSpacing.xs : 0)
                            )

                            VStack(spacing: OrbitSpacing.xs) {
                                if showBatchApprove {
                                    HStack {
                                        Spacer()
                                        Button {
                                            OrbitHaptics.trigger(.action)
                                            store.approveLowRiskBatch(decisions: batchCandidates)
                                        } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: "checkmark.shield")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .accessibilityHidden(true)
                                                Text(OrbitL10n.fmt("Approve %d Low-Risk", batchCandidates.count))
                                                    .font(OrbitTypography.meta(.semibold))
                                                    .monospacedDigit()
                                            }
                                            .foregroundStyle(palette.onPrimary)
                                            .padding(.horizontal, 12)
                                            .frame(height: 30)
                                            .background(palette.primary, in: Capsule())
                                            .frame(minHeight: OrbitSpacing.hitTarget)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(OrbitDockPressableButtonStyle())
                                        .disabled(isTransitionGuarded)
                                        .opacity(isTransitionGuarded ? 0.65 : 1.0)
                                    }
                                }

                                switch currentEntry {
                                case let .planApproval(plan):
                                    let resolvedPlanTitle: String = {
                                        if let pt = plan.planTitle, !pt.isEmpty { return pt }
                                        return plan.title
                                    }()
                                    let parsedPlan = OrbitParsedPlanApproval(
                                        requestId: plan.requestId,
                                        title: resolvedPlanTitle,
                                        planMarkdown: plan.planMarkdown,
                                        planFilePath: plan.planFilePath,
                                        allowedPrompts: plan.allowedPrompts
                                    )
                                    PlanReviewCardView(
                                        store: store,
                                        plan: parsedPlan,
                                        queuePosition: currentIdx + 1,
                                        totalQueued: totalCount,
                                        isSubmitting: submittingRequestIds.contains(plan.requestId) || isTransitionGuarded,
                                        viewportBudget: cardViewportBudget,
                                        isEditorPresented: $isPlanEditorPresented,
                                        scopedHostId: hostId,
                                        onStepQueue: { delta in
                                            stepQueue(by: delta, total: totalCount)
                                        },
                                        onResolvePlan: { action, editedMd, feedback, mode in
                                            submitPlanApproval(
                                                hostId: hostId,
                                                agentId: agentId,
                                                requestId: plan.requestId,
                                                action: action,
                                                editedPlanMarkdown: editedMd,
                                                feedback: feedback,
                                                targetMode: mode
                                            )
                                        }
                                    )

                                case let .permission(item):
                                    if case let .permissionRequest(_, requestId, title, commandOrPath, detail, allowedDecisions, _, _, planApproval, _, _) = item {
                                        let (toolName, argsJson): (String?, String?) = {
                                            if case let .generic(tn, args) = detail { return (tn, args) }
                                            return (nil, nil)
                                        }()
                                        let resolvedPlan: OrbitParsedPlanApproval? = {
                                            if let p = planApproval {
                                                let resolvedTitle = (p.planTitle?.isEmpty == false) ? (p.planTitle ?? title) : title
                                                return OrbitParsedPlanApproval(
                                                    requestId: requestId,
                                                    title: resolvedTitle,
                                                    planMarkdown: p.planMarkdown,
                                                    planFilePath: p.planFilePath,
                                                    allowedPrompts: p.allowedPrompts
                                                )
                                            }
                                            return OrbitPlanApprovalLogic.parsePlanApproval(
                                                requestId: requestId,
                                                title: title,
                                                commandOrPath: commandOrPath,
                                                toolName: toolName,
                                                argumentsJson: argsJson
                                            )
                                        }()
                                        if let parsedPlan = resolvedPlan {
                                            PlanReviewCardView(
                                                store: store,
                                                plan: parsedPlan,
                                                queuePosition: currentIdx + 1,
                                                totalQueued: totalCount,
                                                isSubmitting: submittingRequestIds.contains(requestId) || isTransitionGuarded,
                                                viewportBudget: cardViewportBudget,
                                                isEditorPresented: $isPlanEditorPresented,
                                                scopedHostId: hostId,
                                                onStepQueue: { delta in
                                                    stepQueue(by: delta, total: totalCount)
                                                },
                                                onResolvePlan: { action, editedMd, feedback, mode in
                                                    submitPlanApproval(
                                                        hostId: hostId,
                                                        agentId: agentId,
                                                        requestId: requestId,
                                                        action: action,
                                                        editedPlanMarkdown: editedMd,
                                                        feedback: feedback,
                                                        targetMode: mode
                                                    )
                                                }
                                            )
                                        } else {
                                            PermissionApprovalCard(
                                                requestId: requestId,
                                                title: title,
                                                commandOrPath: commandOrPath,
                                                detail: detail,
                                                allowedDecisions: allowedDecisions,
                                                queuePosition: currentIdx + 1,
                                                totalQueued: totalCount,
                                                isSubmitting: submittingRequestIds.contains(requestId) || isTransitionGuarded,
                                                viewportBudget: cardViewportBudget,
                                                onResolve: { decision in
                                                    guard !isTransitionGuarded else { return }
                                                    guard !submittingRequestIds.contains(requestId) else { return }
                                                    let capturedHostId = hostId
                                                    let capturedAgentId = agentId
                                                    beginSubmission(requestId: requestId)
                                                    activateTransitionGuard()
                                                    store.resolvePermission(
                                                        hostId: capturedHostId,
                                                        agentId: capturedAgentId,
                                                        requestId: requestId,
                                                        decision: decision
                                                    ) { _, errMsg in
                                                        clearSubmission(requestId: requestId)
                                                        if let errMsg, !errMsg.isEmpty,
                                                           store.selectedHostId == capturedHostId,
                                                           store.selectedAgentId == capturedAgentId {
                                                            store.showToast(OrbitErrorFormatter.humanize(errMsg), isWarning: true)
                                                        }
                                                    }
                                                },
                                                onStepQueue: { delta in
                                                    stepQueue(by: delta, total: totalCount)
                                                }
                                            )
                                        }
                                    }

                                case let .question(item):
                                    if case let .questionRequest(_, requestId, questions, _, _) = item {
                                        QuestionDecisionCard(
                                            store: store,
                                            hostId: hostId,
                                            agentId: agentId,
                                            requestId: requestId,
                                            questions: questions,
                                            viewportBudget: cardViewportBudget,
                                            queuePosition: currentIdx + 1,
                                            totalQueued: totalCount,
                                            onDidSubmit: {
                                                activateTransitionGuard()
                                            },
                                            onStepQueue: { delta in
                                                stepQueue(by: delta, total: totalCount)
                                            }
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, OrbitDockMetrics.horizontalInset)
                    .padding(.top, OrbitSpacing.xs)
                    .padding(.bottom, OrbitSpacing.xs)
                }
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(
            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
            value: hasAnyDockContent
        )
        .onReceive(versionObserver.decisionDockVersion) { nextVersion in
            if observedDecisionDockVersion != nextVersion {
                observedDecisionDockVersion = nextVersion
            }
        }
        .onChange(of: queueIds) { _, nextIds in
            if focusedIndex >= nextIds.count {
                focusedIndex = max(0, nextIds.count - 1)
            }
            let activeIds = Set(
                buildCombinedQueue(
                    permissions: pendingPermissions,
                    questions: pendingQuestions,
                    pendingPlan: stageState.pendingPlanApproval
                ).compactMap(\.requestId)
            )
            let staleIds = submittingRequestIds.subtracting(activeIds)
            for staleId in staleIds {
                clearSubmission(requestId: staleId)
            }
            for trackedId in Array(safetyUnlockTasks.keys) where !activeIds.contains(trackedId) {
                safetyUnlockTasks[trackedId]?.cancel()
                safetyUnlockTasks.removeValue(forKey: trackedId)
            }
            if nextIds.isEmpty {
                clearTransitionGuard()
            }
        }
        .onChange(of: scopeKey) {
            focusedIndex = 0
            cancelAllTimers()
        }
        .onDisappear {
            cancelAllTimers()
        }
    }

    private func submitPlanApproval(
        hostId: String?,
        agentId: String?,
        requestId: String,
        action: PlanApprovalAction,
        editedPlanMarkdown: String?,
        feedback: String?,
        targetMode: FfiSessionMode?
    ) {
        guard !isTransitionGuarded else { return }
        guard !submittingRequestIds.contains(requestId) else { return }
        let capturedHostId = hostId
        let capturedAgentId = agentId
        beginSubmission(requestId: requestId)
        activateTransitionGuard()
        store.resolvePlanApproval(
            hostId: capturedHostId,
            agentId: capturedAgentId,
            requestId: requestId,
            action: action,
            editedPlanMarkdown: editedPlanMarkdown,
            feedback: feedback,
            targetMode: targetMode
        ) { ok, errMsg in
            clearSubmission(requestId: requestId)
            if !ok, let errMsg, !errMsg.isEmpty,
               store.selectedHostId == capturedHostId,
               store.selectedAgentId == capturedAgentId {
                store.showToast(OrbitErrorFormatter.humanize(errMsg), isWarning: true)
            }
        }
    }

    private func activateTransitionGuard() {
        transitionGuardTask?.cancel()
        isTransitionGuarded = true
        transitionGuardTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.transitionGuardNanoseconds)
            guard !Task.isCancelled else { return }
            isTransitionGuarded = false
            transitionGuardTask = nil
        }
    }

    private func clearTransitionGuard() {
        transitionGuardTask?.cancel()
        transitionGuardTask = nil
        isTransitionGuarded = false
    }

    private func beginSubmission(requestId: String) {
        submittingRequestIds.insert(requestId)
        safetyUnlockTasks[requestId]?.cancel()
        safetyUnlockTasks[requestId] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.safetyUnlockNanoseconds)
            guard !Task.isCancelled else { return }
            submittingRequestIds.remove(requestId)
            safetyUnlockTasks.removeValue(forKey: requestId)
        }
    }

    private func clearSubmission(requestId: String) {
        safetyUnlockTasks[requestId]?.cancel()
        safetyUnlockTasks.removeValue(forKey: requestId)
        submittingRequestIds.remove(requestId)
    }

    private func cancelAllTimers() {
        clearTransitionGuard()
        for task in safetyUnlockTasks.values {
            task.cancel()
        }
        safetyUnlockTasks.removeAll()
        submittingRequestIds.removeAll()
    }

    private func stepQueue(by delta: Int, total: Int) {
        guard total > 1 else { return }
        OrbitHaptics.trigger(.light)
        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
            let current = min(max(focusedIndex, 0), total - 1)
            focusedIndex = (current + delta + total) % total
        }
    }
}

// MARK: - Queue Stepper Pill (`< 1/N >`, unclipped 44×44pt chevron targets)

struct DecisionQueueStepperPill: View {
    let position: Int
    let total: Int
    let accent: Color
    let onStep: (Int) -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            Button {
                onStep(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(accent)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitDockPressableButtonStyle())
            .accessibilityLabel(OrbitL10n.tr("Previous Pending Decision"))

            Text("\(position)/\(total)")
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(accent)
                .fixedSize()
                .accessibilityLabel(OrbitL10n.fmt("%d of %d", position, total))

            Button {
                onStep(1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(accent)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitDockPressableButtonStyle())
            .accessibilityLabel(OrbitL10n.tr("Next Pending Decision"))
        }
        .background {
            Capsule()
                .fill(accent.opacity(palette.isDark ? 0.14 : 0.10))
                .overlay(
                    Capsule()
                        .strokeBorder(accent.opacity(palette.isDark ? 0.28 : 0.22), lineWidth: 0.5)
                )
                .frame(height: 28)
                .padding(.horizontal, 6)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Always-Visible Awaiting-Permission Subagents Strip (H-20)

private struct AwaitingSubagentPermissionsStrip: View {
    let pendingChildren: [FfiAgentCard]
    let onInspect: (FfiAgentCard) -> Void
    let onOpen: (FfiAgentCard) -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack(spacing: 6) {
            ForEach(pendingChildren, id: \.agentId) { child in
                let displayTitle = child.title.isEmpty
                    ? OrbitL10n.tr("Subagent awaiting approval")
                    : child.title
                let a11yName = child.title.isEmpty ? OrbitL10n.tr("Subagent") : child.title

                HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                    CachedSubagentAvatarView(
                        seed: child.agentId,
                        size: 28,
                        statusDotColor: palette.warning
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayTitle)
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Text(OrbitL10n.fmt("%@ · Needs permission", child.providerLabel))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)

                    Spacer(minLength: 4)

                    HStack(spacing: 6) {
                        Button {
                            onInspect(child)
                        } label: {
                            Text(OrbitL10n.tr("Inspect"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(palette.subtleFill, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle())
                        .accessibilityLabel(OrbitL10n.fmt("Inspect %@", a11yName))

                        Button {
                            onOpen(child)
                        } label: {
                            Text(OrbitL10n.tr("Open"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(
                                    palette.warning.opacity(palette.isDark ? 0.16 : 0.12),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(palette.warning.opacity(0.26), lineWidth: 0.5)
                                )
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle())
                        .accessibilityLabel(OrbitL10n.fmt("Open %@", a11yName))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.xs)
                .frame(minHeight: OrbitSpacing.hitTarget + OrbitSpacing.sm)
                .background(palette.elevated)
                .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous)
                        .strokeBorder(
                            palette.borderDefault,
                            lineWidth: OrbitDockMetrics.cardBorderWidth(isDark: palette.isDark)
                        )
                )
                .shadow(
                    color: OrbitDockMetrics.cardShadowColor(palette: palette),
                    radius: OrbitDockMetrics.cardShadowRadius,
                    y: OrbitDockMetrics.cardShadowY
                )
            }
        }
    }
}
