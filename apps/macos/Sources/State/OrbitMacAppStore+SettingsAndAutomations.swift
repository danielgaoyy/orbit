import Foundation

// MARK: - Phase 4 Store Extensions (MenuBar Approvals, 16-Section Settings & Automations)

extension OrbitMacAppStore {
    public var totalPendingApprovalCount: Int {
        fleet.hosts.reduce(0) { $0 + Int($1.pendingApprovalCount) }
    }

    /// Dispatches a prompt directly from the global Quick Dispatch floating panel WITHOUT reading,
    /// overwriting, or clearing `store.composer` or its staged attachments.
    public func dispatchQuickPrompt(_ rawPrompt: String, startNewSession: Bool) async {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core else { return }

        if startNewSession || activeScope == nil {
            guard let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
                showToast(OrbitL10n.tr("Connect or pair a host first"))
                return
            }
            let cwd = draftCwd.isEmpty ? "~" : draftCwd
            let provider = draftProvider
            let mode = draftMode
            let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.createAgentFull(
                    hostId: hostId,
                    cwd: cwd,
                    extraDirs: [],
                    provider: provider,
                    acpAgentId: nil,
                    model: nil,
                    effort: nil,
                    mode: mode,
                    initialPrompt: trimmed,
                    initialDisplayPrompt: trimmed,
                    initialBadges: [],
                    worktreeBranch: nil
                )
            }
            guard !createdAgentId.isEmpty else {
                showToast(OrbitL10n.tr("Failed to start new session"))
                return
            }
            selectSession(hostId: hostId, agentId: createdAgentId)
            await fleet.refreshSidebar(core: core)
            return
        }

        guard let scope = activeScope else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: trimmed,
                        displayPrompt: trimmed,
                        badges: [],
                        behavior: .queue,
                        messageId: UUID().uuidString
                    )
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription)
        }
    }

    /// Scans active/attention sessions for newly arrived pending approvals and fires
    /// `onNewPendingApproval` exactly once per `requestId` for native macOS notifications.
    public func dispatchNewApprovalNotificationsIfNeeded() {
        guard onNewPendingApproval != nil, let core = session?.core else { return }
        var candidates: [(hostId: String, agentId: String, title: String)] = []
        if let scope = activeScope {
            candidates.append((scope.hostId, scope.agentId, activeAgent?.title ?? scope.agentId))
        }
        for item in (fleet.sidebar?.needsAttention ?? []).prefix(4) {
            if !candidates.contains(where: { $0.hostId == item.hostId && $0.agentId == item.agent.agentId }) {
                candidates.append((item.hostId, item.agent.agentId, item.agent.title))
            }
        }
        guard !candidates.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            for entry in candidates {
                let stage: FfiAgentStage
                if let cached = self.stagePool.existingStore(
                    for: OrbitSessionScopeKey(hostId: entry.hostId, agentId: entry.agentId)
                )?.stage {
                    stage = cached
                } else {
                    stage = await OrbitCoreExecutor.shared.run(lane: .utility) {
                        core.agentStage(hostId: entry.hostId, agentId: entry.agentId)
                    }
                }
                for item in stage.pendingPermissions {
                    if case let .permissionRequest(_, requestId, title, commandOrPath, _, _, resolvedDecision, _, _, _, _) = item,
                       resolvedDecision == nil,
                       !requestId.isEmpty,
                       !self.notifiedApprovalRequestIds.contains(requestId) {
                        if self.notifiedApprovalRequestIds.count > 256 {
                            self.notifiedApprovalRequestIds.removeAll()
                        }
                        self.notifiedApprovalRequestIds.insert(requestId)
                        let body = commandOrPath.isEmpty ? title : "\(title): \(commandOrPath)"
                        self.onNewPendingApproval?(entry.hostId, entry.agentId, requestId, entry.title, body)
                    }
                }
            }
        }
    }

    /// Resolves a specific permission request on any host/agent (used by interactive notifications & HUD).
    public func resolveApproval(hostId: String, agentId: String, requestId: String, decision: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.resolvePermission(
                    hostId: hostId,
                    agentId: agentId,
                    permissionRequestId: requestId,
                    decision: decision
                )
            }
            guard let self, self.session != nil else { return }
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            if let store = self.stagePool.existingStore(for: scope) {
                await store.refreshDelta(core: core)
            }
            await self.fleet.refreshSidebar(core: core)
        }
    }

    /// Resolves the first pending approval for `(hostId, agentId)` directly from the MenuBar HUD
    /// without forcing the user to switch spaces or open the main workspace window.
    public func resolveFirstPendingApproval(hostId: String, agentId: String, decision: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            let stage: FfiAgentStage = await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.agentStage(hostId: hostId, agentId: agentId)
            }
            guard let self, self.session != nil else { return }
            for item in stage.pendingPermissions {
                if case let .permissionRequest(_, requestId, _, _, _, _, _, _, _, _, _) = item {
                    self.resolveApproval(hostId: hostId, agentId: agentId, requestId: requestId, decision: decision)
                    self.showToast(decision == "allow" ? OrbitL10n.tr("Approved tool request") : OrbitL10n.tr("Denied tool request"))
                    return
                }
            }
            self.showToast(OrbitL10n.tr("Approval already resolved"))
        }
    }

    // MARK: - 16-Section Settings & Automations Hydration

    public func refreshSettingsAndAutomations() async {
        guard let core = session?.core, let desktop = session?.desktop else { return }
        let targetHostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId

        let hosts = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? desktop.listSshHosts()) ?? []
        }
        sshHosts = hosts

        let sync = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.cloudSyncStatus()
        }
        cloudSyncStatus = sync

        guard let hostId = targetHostId else { return }
        await fleet.refreshHostDetail(hostId: hostId, core: core)

        let plugins = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.listPlugins(hostId: hostId)) ?? []
        }
        let sandbox = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.getSandboxConfig(hostId: hostId)) ?? nil
        }
        let routing = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.getTaskRoutingPolicyJson(hostId: hostId)) ?? ""
        }
        let voice = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? desktop.getVoiceConfigJson(hostId: hostId)) ?? ""
        }
        let harnesses = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.listCliHarnessesJson(hostId: hostId, includeAcp: true)) ?? ""
        }

        installedPlugins = plugins
        activeSandboxPolicy = sandbox
        taskRoutingPolicyJson = routing
        voiceConfigJson = voice
        cliHarnessesJson = harnesses
    }

    public func pairSshHost(alias: String, remotePort: UInt16? = nil) async {
        guard let desktop = session?.desktop else { return }
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let card = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.pairSshHost(alias: trimmed, remotePort: remotePort)
            }
            showToast("\(OrbitL10n.tr("Paired")) \(card.displayName)")
            await refreshFleetAndActiveStage()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func applyRelayUrlToFleet(_ rawUrl: String) async {
        guard let core = session?.core else { return }
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let count = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.applyRelayToFleet(rawRelayUrl: trimmed)
            }
            showToast("\(OrbitL10n.tr("Updated relay on")) \(count) \(OrbitL10n.tr("host(s)"))")
            await refreshFleetAndActiveStage()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func triggerCloudSyncNow() async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncNow()
            }
            cloudSyncStatus = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.cloudSyncStatus()
            }
            showToast(OrbitL10n.tr("Cloud Sync completed"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func refreshActiveHostQuotas() async {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.refreshQuotas(hostId: hostId)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
    }

    public func setPluginEnabled(pluginId: String, enabled: Bool) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.setPluginEnabled(hostId: hostId, pluginId: pluginId, enabled: enabled)
            }
            installedPlugins = await OrbitCoreExecutor.shared.run(lane: .utility) {
                (try? core.listPlugins(hostId: hostId)) ?? []
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func controlGoalRun(goalId: String, action: FfiGoalControlAction) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: action)
            }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func toggleSchedulePaused(_ schedule: FfiScheduleSpec) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        let shouldPause = schedule.status == .active
        await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
            if shouldPause {
                core.pauseSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
            } else {
                core.resumeSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
            }
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
    }

    public func runScheduleOnce(_ schedule: FfiScheduleSpec) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
            core.runScheduleOnce(hostId: hostId, scheduleId: schedule.scheduleId)
        }
        showToast("\(OrbitL10n.tr("Triggered schedule")) \(schedule.name)")
    }

    public func unarchiveAgent(agentId: String) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
            core.unarchiveAgent(hostId: hostId, agentId: agentId)
        }
        await refreshFleetAndActiveStage()
        showToast(OrbitL10n.tr("Restored archived session"))
    }

    public func saveTaskRoutingPolicyJson(_ json: String) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.updateTaskRoutingPolicyJson(hostId: hostId, policyJson: json)
            }
            taskRoutingPolicyJson = updated
            showToast(OrbitL10n.tr("Updated Task Routing policy"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func saveVoiceConfigJson(_ json: String) async {
        guard let desktop = session?.desktop, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try desktop.updateVoiceConfigJson(hostId: hostId, configJson: json)
            }
            voiceConfigJson = updated
            showToast(OrbitL10n.tr("Updated Voice configuration"))
        } catch {
            showToast(error.localizedDescription)
        }
    }
}
