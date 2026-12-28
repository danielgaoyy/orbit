import Foundation

// MARK: - Goal Replace Confirmation Payload

public struct OrbitGoalReplaceConfirmation: Identifiable {
    public let id = UUID()
    public let hostId: String
    public let agentId: String
    public let currentGoal: FfiGoalRunRecord
    public let newObjective: String
    public let onConfirm: @MainActor () -> Void
}

// MARK: - 6-Tab Automations Store Extensions (Goals, Schedules, Monitors, Triggers, Workflows, Hooks)

extension OrbitIosStore {
    public func refreshAllAutomations() {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        automationsRefreshGeneration &+= 1
        let generation = automationsRefreshGeneration
        automationsLoading = true
        Task { @MainActor [weak self] in
            let fetched: (
                [FfiGoalRunRecord],
                [FfiMonitorWatchRecord],
                [FfiConditionalTimerRecord],
                [FfiWorkflowRunRecord],
                [PermissionRuleRecord],
                GuardianConfigSnapshotView?
            ) = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                let goals = (try? core.listGoalRuns(hostId: hid, agentId: nil)) ?? []
                let monitors = (try? core.listMonitorWatches(hostId: hid, agentId: nil)) ?? []
                let timers = (try? core.listConditionalTimers(hostId: hid, agentId: nil, includeResolved: true)) ?? []
                let workflows = (try? core.listWorkflowRuns(hostId: hid, includeCompleted: true)) ?? []
                let rules = (try? core.listPermissionRules(hostId: hid, projectCwd: cwd == "~" ? nil : cwd)) ?? []
                let guardian = try? core.getGuardianConfig(hostId: hid)
                return (goals, monitors, timers, workflows, rules, guardian)
            }
            guard let self,
                  self.core === core,
                  self.selectedHostId == hid,
                  self.hostSelectionEpoch == hostEpoch,
                  self.automationsRefreshGeneration == generation else {
                return
            }
            self.goalRuns = fetched.0
            self.monitorWatches = fetched.1
            self.conditionalTimers = fetched.2
            self.workflowRuns = fetched.3
            self.permissionRules = fetched.4
            self.guardianConfigSnapshot = fetched.5
            self.automationsLoading = false
        }
    }

    // MARK: - 1. Goals

    public func activeGoalRun(forHostId hostId: String?, agentId: String?) -> FfiGoalRunRecord? {
        guard let aid = agentId, !aid.isEmpty else { return nil }
        let trimmedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHostId = (trimmedHost?.isEmpty == false) ? trimmedHost : selectedHostId
        let detailGoals = detail(forHostId: resolvedHostId)?.goalRuns ?? []
        let scopedStoreGoals: [FfiGoalRunRecord] = (resolvedHostId != nil && resolvedHostId == selectedHostId) ? goalRuns : []
        guard let goal = OrbitIosGoalShelfModel.selectSessionGoalRun(
            hostDetailGoals: detailGoals,
            storeGoals: scopedStoreGoals,
            agentId: aid
        ), OrbitIosGoalShelfModel.isActiveOrPaused(goal.status) else {
            return nil
        }
        return goal
    }

    public var activeGoalRunForSelectedAgent: FfiGoalRunRecord? {
        activeGoalRun(forHostId: selectedHostId, agentId: selectedAgentId)
    }

    public func hasActiveGoalRun(hostId: String, agentId: String) -> Bool {
        activeGoalRun(forHostId: hostId, agentId: agentId) != nil
    }

    public func requestEditActiveGoal() {
        guard activeGoalRunForSelectedAgent != nil else {
            showToast(OrbitL10n.tr("No active goal on this session"))
            return
        }
        goalEditorRequestNonce &+= 1
    }

    /// Handles `/goal`, `/goal edit`, `/goal clear|stop|off|cancel|reset|none`, and active-goal
    /// replacement confirmation before clearing the composer draft. Returns `true` if handled locally.
    public func handleLocalGoalSlashCommandIfNeeded(
        rawText: String,
        explicitDirective: OrbitSlashDirective?,
        hostId: String,
        agentId: String?,
        skipReplaceConfirmation: Bool,
        onConfirmReplace: @escaping @MainActor () -> Void
    ) -> Bool {
        let action = OrbitGoalSlashCommandLogic.classify(
            rawText: rawText,
            explicitDirectiveRaw: explicitDirective?.rawValue
        )
        switch action {
        case .none:
            return false
        case .clear:
            clearCurrentComposerDraftForLocalSlash()
            if let active = activeGoalRun(forHostId: hostId, agentId: agentId) {
                controlGoal(goalId: active.goalId, action: .cancel)
            } else {
                showToast(OrbitL10n.tr("No active goal on this session"))
            }
            return true
        case .edit:
            clearCurrentComposerDraftForLocalSlash()
            if activeGoalRun(forHostId: hostId, agentId: agentId) != nil {
                requestEditActiveGoal()
            } else {
                showToast(OrbitL10n.tr("No active goal on this session"))
            }
            return true
        case .inspect:
            if activeGoalRun(forHostId: hostId, agentId: agentId) != nil {
                clearCurrentComposerDraftForLocalSlash()
                requestEditActiveGoal()
            } else {
                hapticWarning()
                showToast(OrbitL10n.tr("Enter a goal objective after /goal"), isWarning: true)
                requestComposerFocus()
            }
            return true
        case let .start(objective):
            if !skipReplaceConfirmation,
               let aid = agentId,
               !aid.isEmpty,
               let existing = activeGoalRun(forHostId: hostId, agentId: aid) {
                pendingGoalReplaceConfirmation = OrbitGoalReplaceConfirmation(
                    hostId: hostId,
                    agentId: aid,
                    currentGoal: existing,
                    newObjective: objective,
                    onConfirm: onConfirmReplace
                )
                return true
            }
            return false
        }
    }

    private func clearCurrentComposerDraftForLocalSlash() {
        composerText = ""
        slashDirective = nil
        if let hid = selectedHostId {
            composerState.clearSqliteDraftNow(store: self, hostId: hid, agentId: selectedAgentId)
        }
    }

    public func startGoalRun(
        objective: String,
        criteria: [String],
        verifyCommand: String?,
        maxIterations: UInt32?,
        maxDurationSecs: UInt64?
    ) {
        guard let core, let hid = selectedHostId else { return }
        let targetAgentId = selectedAgentId
            ?? selectedHostDetail?.agents.first(where: { $0.archivedAtRfc3339 == nil })?.agentId
            ?? ""
        guard !targetAgentId.isEmpty else {
            showToast("Start or select a session first")
            return
        }
        let cleanVerify = verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = StartGoalRunRequest(
            hostId: hid,
            agentId: targetAgentId,
            objective: objective.trimmingCharacters(in: .whitespacesAndNewlines),
            criteria: criteria.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            verifyCommand: (cleanVerify?.isEmpty == false) ? cleanVerify : nil,
            maxIterations: maxIterations,
            maxDurationSecs: maxDurationSecs,
            replaceExisting: false,
            dispatchInitialPrompt: nil
        )
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let record: FfiGoalRunRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.startGoal(req: req)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertGoalRecord(record)
                self.hapticSuccess()
                self.showToast("Goal started")
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func controlGoal(goalId: String, action: FfiGoalControlAction) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let updated: FfiGoalRunRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.controlGoalRun(hostId: hid, goalId: goalId, action: action)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertGoalRecord(updated)
                self.hapticLight()
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    @discardableResult
    public func controlGoalRunScoped(
        hostId: String? = nil,
        goalId: String,
        action: FfiGoalControlAction
    ) async -> OrbitScopedOutcome<FfiGoalRunRecord> {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.controlGoalRun(hostId: hid, goalId: goalId, action: action)
        }
        if case let .success(updated) = outcome, let hid = targetHost, !hid.isEmpty {
            if selectedHostId == hid {
                upsertGoalRecord(updated)
            }
            reloadHostDetail(hid)
        }
        return outcome
    }

    @discardableResult
    public func updateGoalRunScoped(
        hostId: String? = nil,
        goalId: String,
        objective: String?,
        criteria: [String]?,
        verifyCommand: String?,
        clearVerifyCommand: Bool = false,
        maxIterations: UInt32? = nil,
        maxDurationSecs: UInt64? = nil
    ) async -> OrbitScopedOutcome<FfiGoalRunRecord> {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.updateGoalRun(
                hostId: hid,
                goalId: goalId,
                objective: objective,
                criteria: criteria,
                verifyCommand: verifyCommand,
                clearVerifyCommand: clearVerifyCommand,
                maxIterations: maxIterations,
                maxDurationSecs: maxDurationSecs
            )
        }
        if case let .success(updated) = outcome, let hid = targetHost, !hid.isEmpty {
            if selectedHostId == hid {
                upsertGoalRecord(updated)
            }
            reloadHostDetail(hid)
        }
        return outcome
    }

    func upsertGoalRecord(_ record: FfiGoalRunRecord) {
        if let idx = goalRuns.firstIndex(where: { $0.goalId == record.goalId }) {
            goalRuns[idx] = record
        } else {
            goalRuns.insert(record, at: 0)
        }
        composerState.undismissGoalInShelf(record.goalId)
    }

    // MARK: - 3. Monitors

    public func createMonitorWatch(
        name: String,
        kind: MonitorKind,
        expiresInSecs: UInt64?
    ) {
        guard let core, let hid = selectedHostId else { return }
        let targetAgentId = selectedAgentId
            ?? selectedHostDetail?.agents.first(where: { $0.archivedAtRfc3339 == nil })?.agentId
            ?? ""
        guard !targetAgentId.isEmpty else {
            showToast("Start or select a session first")
            return
        }
        let req = StartMonitorWatchRequest(
            hostId: hid,
            agentId: targetAgentId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: kind,
            expiresInSecs: expiresInSecs
        )
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let record: FfiMonitorWatchRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.createMonitor(req: req)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertMonitorRecord(record)
                self.hapticSuccess()
                self.showToast("Monitor active")
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func stopMonitor(monitorId: String) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let updated: FfiMonitorWatchRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.stopMonitorWatch(hostId: hid, monitorId: monitorId)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertMonitorRecord(updated)
                self.hapticLight()
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    private func upsertMonitorRecord(_ record: FfiMonitorWatchRecord) {
        if let idx = monitorWatches.firstIndex(where: { $0.monitorId == record.monitorId }) {
            monitorWatches[idx] = record
        } else {
            monitorWatches.insert(record, at: 0)
        }
    }

    // MARK: - 4. Triggers (Conditional Timers)

    public func createConditionalTrigger(
        durationSeconds: UInt64,
        prompt: String,
        condition: TimerCondition
    ) {
        guard let core, let hid = selectedHostId else { return }
        let targetAgentId = selectedAgentId
            ?? selectedHostDetail?.agents.first(where: { $0.archivedAtRfc3339 == nil })?.agentId
            ?? ""
        guard !targetAgentId.isEmpty else {
            showToast("Start or select a session first")
            return
        }
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let record: FfiConditionalTimerRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.createTimer(
                        hostId: hid,
                        agentId: targetAgentId,
                        durationSeconds: durationSeconds,
                        prompt: cleanPrompt,
                        condition: condition
                    )
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertTimerRecord(record)
                self.hapticSuccess()
                self.showToast("Trigger armed")
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func fireConditionalTriggerNow(timerId: String) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let updated: FfiConditionalTimerRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.fireConditionalTimerNow(hostId: hid, timerId: timerId)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertTimerRecord(updated)
                self.hapticMedium()
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func cancelConditionalTrigger(timerId: String) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let updated: FfiConditionalTimerRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.cancelConditionalTimer(hostId: hid, timerId: timerId)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertTimerRecord(updated)
                self.hapticLight()
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    private func upsertTimerRecord(_ record: FfiConditionalTimerRecord) {
        if let idx = conditionalTimers.firstIndex(where: { $0.timerId == record.timerId }) {
            conditionalTimers[idx] = record
        } else {
            conditionalTimers.insert(record, at: 0)
        }
    }

    // MARK: - 5. Workflows (DAG / Multi-Step)

    public func startDagWorkflow(
        name: String,
        cwd: String,
        steps: [DagStepSpec],
        defaultProvider: FfiProviderKind,
        defaultMode: FfiSessionMode,
        maxConcurrency: UInt32? = 2
    ) {
        guard let core, let hid = selectedHostId else { return }
        let req = StartDagWorkflowRequest(
            hostId: hid,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            cwd: cwd,
            steps: steps,
            defaultProvider: defaultProvider.coreProviderKind,
            defaultMode: defaultMode.coreSessionMode,
            maxConcurrency: maxConcurrency
        )
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let record: FfiWorkflowRunRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.startWorkflow(req: req)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertWorkflowRecord(record)
                self.hapticSuccess()
                self.showToast("Workflow started")
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func cancelWorkflow(runId: String) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let updated: FfiWorkflowRunRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.cancelWorkflowRun(hostId: hid, runId: runId)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.upsertWorkflowRecord(updated)
                self.hapticLight()
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    private func upsertWorkflowRecord(_ record: FfiWorkflowRunRecord) {
        if let idx = workflowRuns.firstIndex(where: { $0.runId == record.runId }) {
            workflowRuns[idx] = record
        } else {
            workflowRuns.insert(record, at: 0)
        }
    }

    // MARK: - 6. Hooks (Permission Rules & Guardian Policy)

    public func upsertHookPermissionRule(_ input: UpsertPermissionRuleInput) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let saved: PermissionRuleRecord = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.upsertPermissionRule(hostId: hid, rule: input)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                if let idx = self.permissionRules.firstIndex(where: { $0.id == saved.id }) {
                    self.permissionRules[idx] = saved
                } else {
                    self.permissionRules.insert(saved, at: 0)
                }
                self.hapticSuccess()
                self.showToast("Rule saved")
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func deleteHookPermissionRule(ruleId: String) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.deletePermissionRule(hostId: hid, ruleId: ruleId)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.permissionRules.removeAll(where: { $0.id == ruleId })
                self.hapticMedium()
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func updateGuardianPolicy(_ config: GuardianPolicyConfig) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            do {
                let snap: GuardianConfigSnapshotView = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.updateGuardianConfig(hostId: hid, config: config)
                }
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.guardianConfigSnapshot = snap
                self.hapticLight()
            } catch {
                guard let self, self.core === core, self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }
}
