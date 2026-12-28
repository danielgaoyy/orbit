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

    // MARK: - 5. Workflows (DAG / Multi-Step)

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

}
