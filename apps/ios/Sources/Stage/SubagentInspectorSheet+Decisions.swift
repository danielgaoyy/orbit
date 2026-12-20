import SwiftUI

// MARK: - Subagent Inspector Scoped Decisions & Reload Coalescing

extension SubagentInspectorSheet {
    var decisionSourceScope: (hostId: String, agentId: String, stage: FfiAgentStage)? {
        if let childId = target.childAgentId, let stage = scopedStage {
            return (target.hostId, childId, stage)
        }
        if target.providerSubagentId != nil, isForegroundRunning {
            let parentHost = target.resolvedParentHostId
            let parentId = target.parentAgentId
            if parentHost == store.selectedHostId,
               parentId == store.selectedAgentId,
               let mainStage = store.agentStage {
                return (parentHost, parentId, mainStage)
            }
            if let fallback = parentFallbackStage {
                return (parentHost, parentId, fallback)
            }
        }
        return nil
    }

    func buildScopedDecisionQueue(
        source: (hostId: String, agentId: String, stage: FfiAgentStage)?
    ) -> [ScopedSubagentDecisionEntry] {
        guard let source else { return [] }
        let stage = source.stage
        var entries: [ScopedSubagentDecisionEntry] = []
        var seenPermIds: Set<String> = []
        for item in stage.pendingPermissions {
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item {
                seenPermIds.insert(rid)
            }
            entries.append(.permission(item))
        }
        for item in stage.pendingQuestions {
            entries.append(.question(item))
        }
        if let plan = stage.pendingPlanApproval, !seenPermIds.contains(plan.requestId) {
            entries.append(.planApproval(plan))
        }
        return entries.sorted { $0.seq < $1.seq }
    }

    func planReviewCard(
        plan: OrbitParsedPlanApproval,
        hostId: String,
        agentId: String,
        queuePosition: Int,
        totalQueued: Int
    ) -> some View {
        let capturedTargetId = target.id
        return PlanReviewCardView(
            store: store,
            plan: plan,
            queuePosition: queuePosition,
            totalQueued: totalQueued,
            isSubmitting: submittingRequestIds.contains(plan.requestId),
            scopedHostId: hostId,
            scopedCwd: effectiveCwd,
            scopedMode: store.detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })?.mode,
            onStepQueue: { delta in stepDecisionQueue(delta: delta, total: totalQueued) },
            onResolvePlan: { action, editedMd, feedback, mode in
                guard !submittingRequestIds.contains(plan.requestId) else { return }
                submittingRequestIds.insert(plan.requestId)
                store.resolvePlanApproval(
                    hostId: hostId,
                    agentId: agentId,
                    requestId: plan.requestId,
                    action: action,
                    editedPlanMarkdown: editedMd,
                    feedback: feedback,
                    targetMode: mode
                ) { ok, errMsg in
                    guard activeInspectorTargetId == capturedTargetId else { return }
                    submittingRequestIds.remove(plan.requestId)
                    if !ok, let errMsg, !errMsg.isEmpty {
                        let humanized = OrbitErrorFormatter.humanize(errMsg)
                        if store.toastMessage != humanized {
                            store.showToast(humanized, isWarning: true)
                        }
                    }
                }
            }
        )
    }

    @ViewBuilder
    func scopedDecisionDock(
        hostId: String,
        agentId: String,
        queue: [ScopedSubagentDecisionEntry]
    ) -> some View {
        let idx = min(max(0, focusedDecisionIndex), max(0, queue.count - 1))
        let total = queue.count
        if !queue.isEmpty {
            let entry = queue[idx]
            let capturedTargetId = target.id
            VStack(spacing: OrbitSpacing.xs) {
                switch entry {
                case let .planApproval(plan):
                    let resolvedTitle = (plan.planTitle?.isEmpty == false) ? (plan.planTitle ?? plan.title) : plan.title
                    let parsed = OrbitParsedPlanApproval(
                        requestId: plan.requestId,
                        title: resolvedTitle,
                        planMarkdown: plan.planMarkdown,
                        planFilePath: plan.planFilePath,
                        allowedPrompts: plan.allowedPrompts
                    )
                    planReviewCard(
                        plan: parsed,
                        hostId: hostId,
                        agentId: agentId,
                        queuePosition: idx + 1,
                        totalQueued: total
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
                            planReviewCard(
                                plan: parsedPlan,
                                hostId: hostId,
                                agentId: agentId,
                                queuePosition: idx + 1,
                                totalQueued: total
                            )
                        } else {
                            PermissionApprovalCard(
                                store: store,
                                requestId: requestId,
                                title: title,
                                commandOrPath: commandOrPath,
                                detail: detail,
                                allowedDecisions: allowedDecisions,
                                queuePosition: idx + 1,
                                totalQueued: total,
                                isSubmitting: submittingRequestIds.contains(requestId)
                                    || CFAbsoluteTimeGetCurrent() < transitionGuardUntil,
                                onResolve: { decision in
                                    guard CFAbsoluteTimeGetCurrent() >= transitionGuardUntil else { return }
                                    guard !submittingRequestIds.contains(requestId) else { return }
                                    submittingRequestIds.insert(requestId)
                                    permissionReleaseTasks[requestId]?.cancel()
                                    permissionReleaseTasks[requestId] = Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                                        guard !Task.isCancelled, activeInspectorTargetId == capturedTargetId else { return }
                                        permissionReleaseTasks.removeValue(forKey: requestId)
                                        submittingRequestIds.remove(requestId)
                                    }
                                    store.resolvePermission(
                                        hostId: hostId,
                                        agentId: agentId,
                                        requestId: requestId,
                                        decision: decision
                                    ) { ok, errMsg in
                                        guard activeInspectorTargetId == capturedTargetId else { return }
                                        if !ok || (errMsg?.isEmpty == false) {
                                            permissionReleaseTasks.removeValue(forKey: requestId)?.cancel()
                                            submittingRequestIds.remove(requestId)
                                            if let errMsg, !errMsg.isEmpty {
                                                store.showToast(OrbitErrorFormatter.humanize(errMsg), isWarning: true)
                                            }
                                        }
                                    }
                                },
                                onStepQueue: { delta in stepDecisionQueue(delta: delta, total: total) }
                            )
                        }
                    }

                case let .question(item):
                    if case let .questionRequest(_, requestId, questions, _, _) = item {
                        QuestionDecisionCard(
                            store: store,
                            requestId: requestId,
                            questions: questions,
                            viewportBudget: 320,
                            queuePosition: idx + 1,
                            totalQueued: total,
                            onDidSubmit: {
                                transitionGuardUntil = CFAbsoluteTimeGetCurrent() + 0.35
                            },
                            onStepQueue: { delta in stepDecisionQueue(delta: delta, total: total) },
                            onSubmitAnswers: { answers, completion in
                                store.answerQuestion(
                                    hostId: hostId,
                                    agentId: agentId,
                                    requestId: requestId,
                                    answers: answers
                                ) { ok, errMsg in
                                    completion(ok)
                                    guard activeInspectorTargetId == capturedTargetId else { return }
                                    if let errMsg, !errMsg.isEmpty {
                                        store.showToast(OrbitErrorFormatter.humanize(errMsg), isWarning: true)
                                    }
                                }
                            }
                        )
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .background(palette.canvas)
        }
    }

    func stepDecisionQueue(delta: Int, total: Int) {
        guard total > 1 else { return }
        store.hapticLight()
        let current = min(max(0, focusedDecisionIndex), total - 1)
        focusedDecisionIndex = (current + delta + total) % total
    }

    func cancelBackgroundTasks() {
        reloadGeneration &+= 1
        reloadTask?.cancel()
        reloadTask = nil
        isReloadInFlight = false
        hasPendingCoalescedReload = false
        pendingReloadSubscribe = false
        hydrationTimeoutTask?.cancel()
        hydrationTimeoutTask = nil
        for task in permissionReleaseTasks.values {
            task.cancel()
        }
        permissionReleaseTasks.removeAll()
    }

    func armHydrationTimeout() {
        hydrationTimeoutTask?.cancel()
        hydrationTimeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            isLoading = false
        }
    }

    @MainActor
    func scheduleCoalescedReload(subscribe: Bool, immediate: Bool) {
        if subscribe {
            pendingReloadSubscribe = true
        }
        if isReloadInFlight {
            hasPendingCoalescedReload = true
            return
        }
        reloadTask?.cancel()
        reloadGeneration &+= 1
        let capturedGeneration = reloadGeneration
        let capturedTargetId = target.id
        if activeInspectorTargetId.isEmpty {
            activeInspectorTargetId = capturedTargetId
        }
        reloadTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled,
                  reloadGeneration == capturedGeneration,
                  activeInspectorTargetId == capturedTargetId else {
                return
            }
            await drainCoalescedReloads(
                capturedTargetId: capturedTargetId,
                generation: capturedGeneration
            )
        }
    }

    @MainActor
    private func drainCoalescedReloads(capturedTargetId: String, generation: UInt64) async {
        isReloadInFlight = true
        defer {
            if reloadGeneration == generation {
                isReloadInFlight = false
            }
        }
        repeat {
            let shouldSubscribe = pendingReloadSubscribe
            pendingReloadSubscribe = false
            hasPendingCoalescedReload = false
            await executeReloadOnce(
                subscribe: shouldSubscribe,
                capturedTargetId: capturedTargetId,
                generation: generation
            )
            guard !Task.isCancelled,
                  reloadGeneration == generation,
                  activeInspectorTargetId == capturedTargetId else {
                return
            }
        } while hasPendingCoalescedReload
    }

    @MainActor
    private func executeReloadOnce(
        subscribe: Bool,
        capturedTargetId: String,
        generation: UInt64
    ) async {
        if let childId = target.childAgentId {
            let loaded = await store.loadScopedAgentStage(
                hostId: target.hostId,
                agentId: childId,
                subscribe: subscribe
            )
            guard !Task.isCancelled,
                  reloadGeneration == generation,
                  activeInspectorTargetId == capturedTargetId else {
                return
            }
            if let loaded {
                if !loaded.turns.isEmpty || (scopedStage?.turns.isEmpty ?? true) {
                    scopedStage = loaded
                }
                if !loaded.turns.isEmpty {
                    isLoading = false
                    hydrationTimeoutTask?.cancel()
                }
            }
            if !subscribe {
                isLoading = false
            }
        } else if let subId = target.providerSubagentId {
            let fallback = sanitizedExplicitFallbackPrompt
            let loadedTurns = await store.loadScopedProviderSubagentTurns(
                hostId: target.resolvedParentHostId,
                parentAgentId: target.parentAgentId,
                subagentId: subId,
                fallbackPrompt: OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(target.fallbackPrompt),
                subscribe: subscribe
            )
            guard !Task.isCancelled,
                  reloadGeneration == generation,
                  activeInspectorTargetId == capturedTargetId else {
                return
            }
            if isForegroundRunning
                && !(target.resolvedParentHostId == store.selectedHostId && target.parentAgentId == store.selectedAgentId) {
                let pStage = await store.loadScopedAgentStage(
                    hostId: target.resolvedParentHostId,
                    agentId: target.parentAgentId,
                    subscribe: false
                )
                guard !Task.isCancelled,
                      reloadGeneration == generation,
                      activeInspectorTargetId == capturedTargetId else {
                    return
                }
                if let pStage {
                    parentFallbackStage = pStage
                }
            }
            // Preserve existing transcript on transient empty refresh (e.g. Core 8-entry LRU eviction)
            if loadedTurns.isEmpty && !providerTurns.isEmpty {
                if !subscribe && !didRetryEmptyProviderSubscribe {
                    didRetryEmptyProviderSubscribe = true
                    hasPendingCoalescedReload = true
                    pendingReloadSubscribe = true
                }
                isLoading = false
                return
            }
            if !loadedTurns.isEmpty {
                didRetryEmptyProviderSubscribe = false
            }
            if isProjectedProviderSubagentPromptOnly(loadedTurns, providerSubagentId: subId) {
                let synthetic: String = {
                    if case let .userPrompt(_, _, text, _, _, _, _, _, _)? = loadedTurns.first?.userPrompt {
                        return text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return ""
                }()
                providerEmptyPrompt = synthetic.isEmpty ? (fallback ?? "") : synthetic
                providerTurns = []
            } else {
                providerEmptyPrompt = loadedTurns.isEmpty ? (fallback ?? "") : ""
                providerTurns = loadedTurns
                if !loadedTurns.isEmpty {
                    isLoading = false
                    hydrationTimeoutTask?.cancel()
                }
            }
            if !subscribe {
                isLoading = false
            }
        } else {
            isLoading = false
        }
    }
}
