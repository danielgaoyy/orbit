import SwiftUI

private func localizedDecisionLabel(_ raw: String) -> String {
    let base = OrbitDecisionLogic.decisionLabel(raw)
    switch base {
    case "Approve", "Accept", "Allow", "Allow Once", "Allow for Session",
         "Always Allow", "Deny", "Reject", "Decline", "Cancel", "Submit":
        return OrbitL10n.tr(base)
    default:
        return base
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
    @ObservedObject private var stageState: OrbitStageStreamState
    let availableHeight: CGFloat
    @Binding var isPlanEditorPresented: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        self._stageState = ObservedObject(wrappedValue: store.stageState)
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
        return !store.activePendingSubagentApprovals.isEmpty || hasBackgroundWaves(store: store)
    }

    /// Awaiting approvals surface independently of the foreground-suppression rule for activity waves.
    @MainActor
    private static func hasBackgroundWaves(store: OrbitIosStore) -> Bool {
        guard !store.isDraftNewSession, !store.isActiveAgentTurnBusy else { return false }
        if store.activeVisibleSubagentCount > 0 || !(store.stageState.agentStage?.insights.backgroundTasks.isEmpty ?? true) {
            return true
        }
        guard let agentId = store.selectedAgentId else { return false }
        let hasLiveGoal: Bool = {
            guard let goal = store.activeGoalRun(forHostId: store.selectedHostId, agentId: agentId) else {
                return false
            }
            return goal.status == .running || goal.status == .verifying
        }()
        return hasLiveGoal || store.conditionalTimers.contains { $0.agentId == agentId && $0.state == .armed }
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

    private func buildSafeBatchCandidates(permissions: [FfiTimelineItem]) -> [OrbitGlobalPendingDecision] {
        guard permissions.count >= 2,
              let hid = store.selectedHostId,
              let aid = store.selectedAgentId else { return [] }
        let hostName = store.activeHost.map { OrbitFormatters.compactHostLabel(for: $0, in: store.hosts) } ?? hid
        let agentTitle = store.activeAgent?.title ?? OrbitL10n.tr("Agent")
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
        let hasBackgroundWaves = Self.hasBackgroundWaves(store: store)
        let hostId = store.selectedHostId
        let agentId = store.selectedAgentId
        let scopeKey = "\(hostId ?? "")::\(agentId ?? "")"
        let heightBudget = availableHeight

        return VStack(spacing: 0) {
            if hasPendingApprovals || hasBackgroundWaves || hasDecisionQueue {
                let batchCandidates = hasDecisionQueue ? buildSafeBatchCandidates(permissions: permissions) : []
                let showBatchApprove = batchCandidates.count >= 2

                OrbitBoundedDockScroll(maxHeight: heightBudget) {
                    VStack(spacing: OrbitSpacing.xs) {
                        // 1. ALWAYS surface awaiting-permission subagents immediately (even while foreground streams, H-20)
                        if hasPendingApprovals {
                            OrbitBoundedDockScroll(maxHeight: hasDecisionQueue ? heightBudget * 0.30 : heightBudget) {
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
                        }

                        // 2. Non-critical background activity waves & subagent crew pill (suppressed while foreground streams, H-20)
                        if hasBackgroundWaves {
                            backgroundActivityWaveStrip
                        }

                        // 3. Pending permissions, clarifying questions, and Wave 0 pending plan approvals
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
                                    - (hasBackgroundWaves ? OrbitSpacing.hitTarget + OrbitSpacing.xs : 0)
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
                                                onResolve: { decision in
                                                    guard !isTransitionGuarded else { return }
                                                    guard !submittingRequestIds.contains(requestId) else { return }
                                                    beginSubmission(requestId: requestId)
                                                    store.resolvePermission(requestId: requestId, decision: decision) { _, errMsg in
                                                        clearSubmission(requestId: requestId)
                                                        if let errMsg, !errMsg.isEmpty {
                                                            store.showToast(OrbitErrorFormatter.humanize(errMsg))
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
                    .padding(.bottom, OrbitDockMetrics.cardShadowClearanceBottom)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: queueIds) { nextIds in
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
        .onChange(of: scopeKey) { _ in
            focusedIndex = 0
            cancelAllTimers()
        }
        .onDisappear {
            cancelAllTimers()
        }
    }

    @ViewBuilder
    private var backgroundActivityWaveStrip: some View {
        let managed = store.visibleManagedSubagents
        let provider = store.visibleProviderSubagents
        let totalSubagents = managed.count + provider.count
        let runningSubagents = managed.filter { $0.isSessionInFlight && !$0.isAwaitingPermission }.count
            + provider.filter { $0.status == .running }.count
        let bgTaskCount = stageState.agentStage?.insights.backgroundTasks.count ?? 0
        let activeAid = store.selectedAgentId
        let goalCount: Int = {
            guard let aid = activeAid,
                  let goal = store.activeGoalRun(forHostId: store.selectedHostId, agentId: aid),
                  goal.status == .running || goal.status == .verifying else {
                return 0
            }
            return 1
        }()
        let timerCount: Int = {
            guard let aid = activeAid else { return 0 }
            return store.conditionalTimers.filter {
                $0.agentId == aid && $0.state == .armed
            }.count
        }()

        OrbitDockHorizontalScrollView {
            OrbitGlassContainer(spacing: OrbitSpacing.xs + 2) {
                HStack(spacing: OrbitSpacing.xs + 2) {
                    if totalSubagents > 0 {
                        let avatarSeeds = Array((managed.map(\.agentId) + provider.map(\.subagentId)).prefix(3))

                        Button {
                            OrbitHaptics.trigger(.light)
                            store.presentSheetSafely(.subagentsList)
                        } label: {
                            HStack(spacing: 6) {
                                HStack(spacing: -6) {
                                    ForEach(avatarSeeds, id: \.self) { seed in
                                        CachedSubagentAvatarView(
                                            seed: seed,
                                            size: 20
                                        )
                                        .overlay(
                                            Circle()
                                                .strokeBorder(palette.elevated, lineWidth: 1.5)
                                        )
                                    }
                                }
                                .accessibilityHidden(true)

                                Text(OrbitL10n.fmt("Subagents · %d", totalSubagents))
                                    .font(OrbitTypography.meta(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgPrimary)

                                if runningSubagents > 0 {
                                    Text(OrbitL10n.fmt("%d running", runningSubagents))
                                        .font(OrbitTypography.meta(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.primary)
                                }

                                Image(systemName: "chevron.up")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: true,
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.borderDefault,
                                fallbackShadowOpacity: palette.isDark ? 0.16 : 0.05
                            )
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                        .accessibilityElement(children: .combine)
                    }

                    if bgTaskCount > 0 {
                        Button {
                            OrbitHaptics.trigger(.light)
                            store.presentSheetSafely(.sessionOverview)
                        } label: {
                            HStack(spacing: 5) {
                                OrbitSpinnerRingView(color: palette.primary, size: 11)
                                Text(
                                    bgTaskCount == 1
                                        ? OrbitL10n.tr("1 background task")
                                        : OrbitL10n.fmt("%d background tasks", bgTaskCount)
                                )
                                .font(OrbitTypography.meta(.medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgSecondary)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: true,
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.borderDefault,
                                fallbackShadowOpacity: palette.isDark ? 0.14 : 0.04
                            )
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                        .accessibilityElement(children: .combine)
                    }

                    if goalCount > 0 || timerCount > 0 {
                        let label: String = {
                            var parts: [String] = []
                            if goalCount > 0 {
                                parts.append(goalCount == 1
                                    ? OrbitL10n.tr("1 goal")
                                    : OrbitL10n.fmt("%d goals", goalCount))
                            }
                            if timerCount > 0 {
                                parts.append(timerCount == 1
                                    ? OrbitL10n.tr("1 timer")
                                    : OrbitL10n.fmt("%d timers", timerCount))
                            }
                            return parts.joined(separator: " · ")
                        }()

                        Button {
                            OrbitHaptics.trigger(.light)
                            store.presentSheetSafely(.automations)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: goalCount > 0 ? "target" : "timer")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.accentViolet)
                                    .accessibilityHidden(true)

                                Text(label)
                                    .font(OrbitTypography.meta(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: true,
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.borderDefault,
                                fallbackShadowOpacity: palette.isDark ? 0.14 : 0.04
                            )
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.horizontal, 1)
            }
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
        beginSubmission(requestId: requestId)
        store.resolvePlanApproval(
            hostId: hostId,
            agentId: agentId,
            requestId: requestId,
            action: action,
            editedPlanMarkdown: editedPlanMarkdown,
            feedback: feedback,
            targetMode: targetMode
        ) { _, _ in
            clearSubmission(requestId: requestId)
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

// MARK: - 1-Tap Permission Approval Card

struct PermissionApprovalCard: View {
    let requestId: String
    let title: String
    let commandOrPath: String
    let detail: FfiToolCallDetail
    let allowedDecisions: [String]
    let queuePosition: Int
    let totalQueued: Int
    let isSubmitting: Bool
    let onResolve: (String) -> Void
    let onStepQueue: (Int) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDetails: Bool = false
    @State private var cachedInspectPayload: (detail: FfiToolCallDetail, payload: OrbitInspectableDecisionPayload)? = nil

    /// `store` is accepted (and ignored) solely for source compatibility with callers;
    /// omitting `@ObservedObject` prevents unrelated store ticks from re-rendering the card.
    init(
        store: OrbitIosStore? = nil,
        requestId: String,
        title: String,
        commandOrPath: String,
        detail: FfiToolCallDetail,
        allowedDecisions: [String],
        queuePosition: Int,
        totalQueued: Int,
        isSubmitting: Bool,
        onResolve: @escaping (String) -> Void,
        onStepQueue: @escaping (Int) -> Void
    ) {
        _ = store
        self.requestId = requestId
        self.title = title
        self.commandOrPath = commandOrPath
        self.detail = detail
        self.allowedDecisions = allowedDecisions
        self.queuePosition = queuePosition
        self.totalQueued = totalQueued
        self.isSubmitting = isSubmitting
        self.onResolve = onResolve
        self.onStepQueue = onStepQueue
    }

    private func computeTargetPreview() -> String {
        switch detail {
        case let .shell(command, _, _, _):
            return "$ \(command)"
        case let .fileEdit(path, _), let .fileRead(path, _, _):
            return path
        default:
            return commandOrPath
        }
    }

    private func computeDecisions(targetPreview: String) -> [String] {
        let base = allowedDecisions.isEmpty ? ["deny", "allow_always", "allow"] : allowedDecisions
        let (toolName, argsJson): (String?, String?) = {
            if case let .generic(tn, args) = detail { return (tn, args) }
            return (nil, nil)
        }()
        let canAlwaysAllow = OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
            title: title,
            commandOrPath: commandOrPath.isEmpty ? targetPreview : commandOrPath,
            toolName: toolName,
            argumentsJson: argsJson,
            allowedDecisions: base
        )
        let filtered = base.filter { canAlwaysAllow || OrbitDecisionLogic.classify($0) != .allowAlways }
        // Unify button order across Live & Demo modes: Deny | Always Allow | Allow
        return filtered.sorted { lhs, rhs in
            decisionOrderRank(lhs) < decisionOrderRank(rhs)
        }
    }

    private func decisionOrderRank(_ raw: String) -> Int {
        switch OrbitDecisionLogic.classify(raw) {
        case .decline, .cancel: return 0
        case .allowAlways, .allowSession: return 1
        case .allowOnce, .custom: return 2
        }
    }

    /// Cheap O(n) check without invoking `JSONSerialization` while details remain collapsed.
    /// Avoids surfacing a no-op `Inspect` button for short single-line commands or paths with no extra detail.
    private func canInspectDetail(targetPreview: String) -> Bool {
        let isLongTarget = targetPreview.contains("\n") || targetPreview.count > 90
        switch detail {
        case let .shell(_, cwd, exitCode, outputPreview):
            return isLongTarget
                || !(cwd?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || exitCode != nil
                || !(outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        case let .fileEdit(_, unifiedDiff):
            return isLongTarget
                || !(unifiedDiff?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        case .fileRead:
            return isLongTarget
        case let .generic(_, argumentsJson):
            let compact = argumentsJson.filter { !$0.isWhitespace }
            return isLongTarget || (!compact.isEmpty && compact != "{}" && compact != "[]")
        case let .search(query, scope):
            let trimmedTarget = targetPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasExtraQuery = !trimmedQuery.isEmpty && trimmedQuery != trimmedTarget
            let hasExtraScope = !(scope?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                && scope?.trimmingCharacters(in: .whitespacesAndNewlines) != trimmedTarget
            return isLongTarget || hasExtraQuery || hasExtraScope
        case let .subagent(_, _, promptPreview):
            let trimmedTarget = targetPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedPrompt = promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            return isLongTarget || (!trimmedPrompt.isEmpty && trimmedPrompt != trimmedTarget)
        }
    }

    private static func buildInspectPayload(for detail: FfiToolCallDetail) -> OrbitInspectableDecisionPayload {
        switch detail {
        case let .shell(command, cwd, exitCode, outputPreview):
            var meta: [String] = []
            if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                meta.append(OrbitL10n.fmt("cwd: %@", cwd))
            }
            if let exitCode {
                meta.append(OrbitL10n.fmt("exit: %d", exitCode))
            }
            let body = [meta.joined(separator: "  ·  "), outputPreview ?? ""]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
            return OrbitDecisionLogic.inspectablePayload(
                rawArgsJson: nil,
                command: command,
                diff: body.isEmpty ? nil : body,
                path: nil
            )
        case let .fileEdit(path, unifiedDiff):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: nil, diff: unifiedDiff, path: path)
        case let .fileRead(path, _, _):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: nil, diff: nil, path: path)
        case let .generic(_, argumentsJson):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: argumentsJson, command: nil, diff: nil, path: nil)
        case let .search(query, scope):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: query, diff: nil, path: scope)
        case let .subagent(_, _, promptPreview):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: promptPreview, diff: nil, path: nil)
        }
    }

    var body: some View {
        let resolvedTarget = computeTargetPreview()
        let resolvedDecisions = computeDecisions(targetPreview: resolvedTarget)
        let resolvedTitle = title.isEmpty ? OrbitL10n.tr("Approval Required") : title

        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(alignment: .center, spacing: OrbitSpacing.xs) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.warning)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)

                Text(resolvedTitle)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if showDetails || canInspectDetail(targetPreview: resolvedTarget) {
                    Button {
                        OrbitHaptics.trigger(.light)
                        let nextShow = !showDetails
                        if nextShow, cachedInspectPayload?.detail != detail {
                            cachedInspectPayload = (detail, Self.buildInspectPayload(for: detail))
                        }
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            showDetails = nextShow
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showDetails ? OrbitL10n.tr("Hide Details") : OrbitL10n.tr("Inspect"))
                                .font(OrbitTypography.meta(.medium))
                            Image(systemName: showDetails ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.sm)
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
                    .accessibilityLabel(showDetails ? OrbitL10n.tr("Hide Details") : OrbitL10n.tr("Inspect"))
                }

                if totalQueued > 1 {
                    DecisionQueueStepperPill(
                        position: queuePosition,
                        total: totalQueued,
                        accent: palette.warning,
                        onStep: onStepQueue
                    )
                }
            }

            if !resolvedTarget.isEmpty {
                OrbitDockHorizontalScrollView {
                    Text(resolvedTarget)
                        .orbitCodeStyle()
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .lineLimit(showDetails ? nil : 3)
                        .padding(.horizontal, OrbitSpacing.sm + 2)
                        .padding(.vertical, OrbitSpacing.sm)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.code)
                .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }

            if showDetails {
                let payload = cachedInspectPayload?.detail == detail
                    ? cachedInspectPayload?.payload ?? Self.buildInspectPayload(for: detail)
                    : Self.buildInspectPayload(for: detail)
                inspectDetailBox(payload: payload, displayedTarget: resolvedTarget)
            }

            decisionButtonsLayout(resolvedDecisions)
                .disabled(isSubmitting)
                .opacity(isSubmitting ? 0.65 : 1.0)
        }
        .padding(OrbitDockMetrics.cardPadding)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardOuterRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: OrbitDockMetrics.cardOuterRadius, style: .continuous)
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
        .onChange(of: requestId) { _ in
            showDetails = false
            cachedInspectPayload = nil
        }
        .onChange(of: detail) { newDetail in
            if showDetails {
                cachedInspectPayload = (newDetail, Self.buildInspectPayload(for: newDetail))
            } else {
                cachedInspectPayload = nil
            }
        }
    }

    @ViewBuilder
    private func inspectDetailBox(
        payload: OrbitInspectableDecisionPayload,
        displayedTarget: String
    ) -> some View {
        let trimmedTarget = displayedTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraCommand: String? = {
            guard let cmd = payload.command, !cmd.isEmpty else { return nil }
            if cmd == trimmedTarget || "$ \(cmd)" == trimmedTarget { return nil }
            return cmd
        }()
        let extraPath: String? = {
            guard let path = payload.path, !path.isEmpty else { return nil }
            if path == trimmedTarget { return nil }
            return path
        }()
        let extraDiff = (payload.diff?.isEmpty == false) ? payload.diff : nil
        let extraJson = (payload.formattedArgsJson?.isEmpty == false) ? payload.formattedArgsJson : nil
        let hasExtraContent = extraCommand != nil || extraPath != nil || extraDiff != nil || extraJson != nil

        if hasExtraContent {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 6) {
                    if let extraCommand {
                        Text(extraCommand)
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let extraPath {
                        Text(OrbitL10n.fmt("Path: %@", extraPath))
                            .font(OrbitTypography.code(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let extraDiff {
                        Text(extraDiff)
                            .orbitCodeStyle()
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let extraJson {
                        Text(extraJson)
                            .orbitCodeStyle()
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(OrbitSpacing.sm + 2)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .scrollDismissesKeyboard(.interactively)
            .frame(maxHeight: 160)
            .background(palette.code)
            .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    @ViewBuilder
    private func decisionButtonsLayout(_ decisions: [String]) -> some View {
        let primaryDecisions = decisions.filter { OrbitDecisionLogic.classify($0) == .allowOnce }
        let secondaryDecisions = decisions.filter { OrbitDecisionLogic.classify($0) != .allowOnce }

        ViewThatFits(in: .horizontal) {
            HStack(spacing: OrbitSpacing.sm) {
                ForEach(decisions, id: \.self) { dec in
                    decisionButton(dec, singleLine: true)
                }
            }

            if !primaryDecisions.isEmpty && !secondaryDecisions.isEmpty {
                VStack(spacing: OrbitSpacing.sm) {
                    if secondaryDecisions.count <= 2 {
                        HStack(spacing: OrbitSpacing.sm) {
                            ForEach(secondaryDecisions, id: \.self) { dec in
                                decisionButton(dec, singleLine: false)
                            }
                        }
                    } else {
                        ForEach(secondaryDecisions, id: \.self) { dec in
                            decisionButton(dec, singleLine: false)
                        }
                    }
                    ForEach(primaryDecisions, id: \.self) { dec in
                        decisionButton(dec, singleLine: false)
                    }
                }
            } else {
                VStack(spacing: OrbitSpacing.sm) {
                    ForEach(decisions, id: \.self) { dec in
                        decisionButton(dec, singleLine: false)
                    }
                }
            }
        }
    }

    private func decisionButton(_ decision: String, singleLine: Bool) -> some View {
        let kind = OrbitDecisionLogic.classify(decision)
        let isDeny = (kind == .decline || kind == .cancel)
        let isAlways = (kind == .allowAlways || kind == .allowSession)
        let isPrimaryAllow = (kind == .allowOnce)
        let label = localizedDecisionLabel(decision)

        return Button {
            onResolve(decision)
        } label: {
            Text(label)
                .font(OrbitTypography.subhead(isPrimaryAllow ? .semibold : .medium))
                .foregroundStyle(
                    isDeny ? palette.danger :
                    isPrimaryAllow ? palette.onPrimary :
                    palette.fgPrimary
                )
                .lineLimit(singleLine ? 1 : 2)
                .fixedSize(horizontal: singleLine, vertical: false)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .padding(.vertical, OrbitSpacing.sm)
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                .background(
                    isDeny ? palette.danger.opacity(palette.isDark ? 0.16 : 0.10) :
                    isPrimaryAllow ? palette.primary :
                    palette.subtleFill
                )
                .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                        .strokeBorder(
                            isDeny ? palette.danger.opacity(0.28) :
                            (isAlways || kind == .custom) ? palette.borderDefault :
                            Color.clear,
                            lineWidth: 0.5
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbitDockPressableButtonStyle())
        .accessibilityLabel(label)
    }
}

// MARK: - Single / Multi-Select & Custom Answer Question Card

struct QuestionDecisionCard: View {
    let store: OrbitIosStore
    let requestId: String
    let questions: [FfiQuestionItem]
    let viewportBudget: CGFloat
    let queuePosition: Int
    let totalQueued: Int
    let onDidSubmit: () -> Void
    let onStepQueue: (Int) -> Void
    var onSubmitAnswers: (([[String]]) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @FocusState private var focusedQuestionId: String?
    @State private var selectedByQuestion: [String: Set<String>] = [:]
    @State private var customInputByQuestion: [String: String] = [:]
    @State private var isSubmittingAnswer: Bool = false
    @State private var submitUnlockTask: Task<Void, Never>? = nil

    private static let leadingIconSlotSize: CGFloat = 18
    private static let submitUnlockNanoseconds: UInt64 = 3_500_000_000

    private var questionsMaxHeight: CGFloat {
        // Reserve vertical room for the anchored header row, submit CTA, and card padding/spacing.
        let chromeReserve: CGFloat = OrbitSpacing.hitTarget + OrbitSpacing.hitTarget + OrbitSpacing.md * 4
        guard viewportBudget > 0 else { return 180 }
        return max(84, viewportBudget - chromeReserve)
    }

    private var canSubmit: Bool {
        guard !isSubmittingAnswer, !questions.isEmpty else { return false }
        return questions.allSatisfy { q in
            let selected = selectedByQuestion[q.id] ?? []
            let custom = (customInputByQuestion[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !selected.isEmpty || !custom.isEmpty
        }
    }

    var body: some View {
        let submitEnabled = canSubmit

        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            HStack(alignment: .center, spacing: OrbitSpacing.xs) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.primary)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Input Requested"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if totalQueued > 1 {
                    DecisionQueueStepperPill(
                        position: queuePosition,
                        total: totalQueued,
                        accent: palette.primary,
                        onStep: { delta in
                            focusedQuestionId = nil
                            onStepQueue(delta)
                        }
                    )
                }
            }
            .frame(minHeight: OrbitSpacing.hitTarget)
            .padding(.horizontal, OrbitDockMetrics.cardPadding)

            OrbitBoundedDockScroll(maxHeight: questionsMaxHeight) {
                questionsListContent
            }

            Button {
                submitAnswers()
            } label: {
                Text(OrbitL10n.tr("Submit Answer"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(submitEnabled ? palette.onPrimary : palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, OrbitSpacing.sm)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(submitEnabled ? palette.primary : palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                            .strokeBorder(submitEnabled ? Color.clear : palette.hairline, lineWidth: 0.5)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitDockPressableButtonStyle())
            .disabled(!submitEnabled)
            .opacity(isSubmittingAnswer ? 0.65 : 1.0)
            .padding(.horizontal, OrbitDockMetrics.cardPadding)
        }
        .padding(.vertical, OrbitDockMetrics.cardPadding)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardOuterRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: OrbitDockMetrics.cardOuterRadius, style: .continuous)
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
        .onChange(of: requestId) { _ in
            focusedQuestionId = nil
            selectedByQuestion = [:]
            customInputByQuestion = [:]
            clearSubmitState()
        }
        .onDisappear {
            focusedQuestionId = nil
            clearSubmitState()
        }
    }

    private var questionsListContent: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            ForEach(Array(questions.enumerated()), id: \.element.id) { index, q in
                let nextQuestionId = (index + 1 < questions.count) ? questions[index + 1].id : nil
                questionBlock(q, nextQuestionId: nextQuestionId)
            }
        }
        .padding(.horizontal, OrbitDockMetrics.cardPadding)
    }

    private func questionBlock(_ q: FfiQuestionItem, nextQuestionId: String?) -> some View {
        let selected = selectedByQuestion[q.id] ?? []
        let isFieldFocused = focusedQuestionId == q.id

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            if let header = q.header, !header.isEmpty {
                Text(header.uppercased())
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
            }

            Text(q.question)
                .orbitBodyStyle(.medium)
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if q.isMultiSelect {
                Text(OrbitL10n.tr("Select all that apply"))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }

            if !q.options.isEmpty {
                VStack(spacing: OrbitSpacing.xs) {
                    ForEach(q.options, id: \.self) { option in
                        let isChosen = selected.contains(option)
                        Button {
                            toggleOption(question: q, option: option)
                        } label: {
                            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                                Image(
                                    systemName: q.isMultiSelect
                                        ? (isChosen ? "checkmark.square.fill" : "square")
                                        : (isChosen ? "largecircle.fill.circle" : "circle")
                                )
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(isChosen ? palette.primary : palette.fgMuted)
                                .frame(width: Self.leadingIconSlotSize, height: Self.leadingIconSlotSize)
                                .accessibilityHidden(true)

                                Text(option)
                                    .font(OrbitTypography.subhead(isChosen ? .medium : .regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)

                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, OrbitSpacing.sm)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .background(isChosen ? palette.activeRowFill : palette.subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                                    .strokeBorder(
                                        isChosen ? palette.borderStrong : palette.hairline,
                                        lineWidth: isChosen ? 0.75 : 0.5
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.985, pressedOpacity: 0.85))
                        .accessibilityLabel(option)
                        .accessibilityAddTraits(isChosen ? .isSelected : [])
                    }
                }
            }

            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                Image(systemName: "pencil")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(isFieldFocused ? palette.primary : palette.fgMuted)
                    .frame(width: Self.leadingIconSlotSize, height: Self.leadingIconSlotSize)
                    .accessibilityHidden(true)

                TextField(
                    OrbitL10n.tr("Custom answer…"),
                    text: Binding(
                        get: { customInputByQuestion[q.id] ?? "" },
                        set: { val in
                            customInputByQuestion[q.id] = val
                            if !q.isMultiSelect && !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                selectedByQuestion[q.id] = []
                            }
                        }
                    )
                )
                .focused($focusedQuestionId, equals: q.id)
                .submitLabel(nextQuestionId == nil ? .done : .next)
                .onSubmit {
                    focusedQuestionId = nextQuestionId
                }
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(palette.code)
            .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                    .strokeBorder(
                        isFieldFocused ? palette.borderStrong : palette.hairline,
                        lineWidth: isFieldFocused ? 1.0 : 0.5
                    )
            )
        }
    }

    private func toggleOption(question: FfiQuestionItem, option: String) {
        focusedQuestionId = nil
        OrbitHaptics.trigger(.light)
        var current = selectedByQuestion[question.id] ?? []
        if question.isMultiSelect {
            if current.contains(option) {
                current.remove(option)
            } else {
                current.insert(option)
            }
        } else {
            if current.contains(option) {
                current.removeAll()
            } else {
                current = [option]
                customInputByQuestion[question.id] = ""
            }
        }
        selectedByQuestion[question.id] = current
    }

    private func submitAnswers() {
        guard !isSubmittingAnswer else { return }
        focusedQuestionId = nil
        isSubmittingAnswer = true
        submitUnlockTask?.cancel()
        submitUnlockTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.submitUnlockNanoseconds)
            guard !Task.isCancelled else { return }
            isSubmittingAnswer = false
            submitUnlockTask = nil
        }

        let payload: [[String]] = questions.map { q in
            var list = Array(selectedByQuestion[q.id] ?? [])
            let custom = (customInputByQuestion[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                list.append(custom)
            }
            return list
        }
        onDidSubmit()
        if let onSubmitAnswers {
            onSubmitAnswers(payload)
        } else {
            store.answerQuestion(requestId: requestId, answers: payload) { _, errMsg in
                clearSubmitState()
                if let errMsg, !errMsg.isEmpty {
                    store.showToast(OrbitErrorFormatter.humanize(errMsg))
                }
            }
        }
    }

    private func clearSubmitState() {
        submitUnlockTask?.cancel()
        submitUnlockTask = nil
        isSubmittingAnswer = false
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

                    HStack(spacing: 0) {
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
