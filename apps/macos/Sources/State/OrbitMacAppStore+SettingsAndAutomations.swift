import AppKit
import Foundation

// MARK: - Phase 4 Store Extensions (MenuBar Approvals, 16-Section Settings & Automations)

extension OrbitMacAppStore {
    public var totalPendingApprovalCount: Int {
        Int(fleet.totalPendingApprovals)
    }

    public var effectiveSettingsHostId: String? {
        if let hid = ui.settingsHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty {
            return hid
        }
        return fleet.selectedHostId ?? fleet.hosts.first?.hostId
    }

    private static func nonEmptyHostId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public func installedPlugins(forHostId hostId: String?) -> [FfiInstalledPlugin] {
        guard let hid = Self.nonEmptyHostId(hostId) ?? effectiveSettingsHostId else { return [] }
        return installedPluginsByHost[hid] ?? []
    }

    public func sandboxPolicy(forHostId hostId: String?) -> FfiSandboxPolicy? {
        guard let hid = Self.nonEmptyHostId(hostId) ?? effectiveSettingsHostId else { return nil }
        return sandboxPolicyByHost[hid]
    }

    public func taskRoutingPolicyJson(forHostId hostId: String?) -> String {
        guard let hid = Self.nonEmptyHostId(hostId) ?? effectiveSettingsHostId else { return "" }
        return taskRoutingPolicyJsonByHost[hid] ?? ""
    }

    public func voiceConfigJson(forHostId hostId: String?) -> String {
        guard let hid = Self.nonEmptyHostId(hostId) ?? effectiveSettingsHostId else { return "" }
        return voiceConfigJsonByHost[hid] ?? ""
    }

    public func cliHarnessesJson(forHostId hostId: String?) -> String {
        guard let hid = Self.nonEmptyHostId(hostId) ?? effectiveSettingsHostId else { return "" }
        return cliHarnessesJsonByHost[hid] ?? ""
    }

    /// Dispatches a prompt directly from the global Quick Dispatch floating panel WITHOUT reading,
    /// overwriting, or clearing `store.composer` or its staged attachments, and without stealing
    /// main-window draft Inspector tabs.
    public func dispatchQuickPrompt(_ rawPrompt: String, startNewSession: Bool) async {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core else { return }

        if startNewSession || activeScope == nil {
            guard let hostId = activeComposerHostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
                showToast(OrbitL10n.tr("Connect or pair a host first"))
                return
            }
            let cwd = draftCwd.isEmpty ? "~" : draftCwd
            let provider = draftProvider
            let acpAgentId: String? = provider == .acp ? draftAcpAgentId : nil
            let model = draftModel
            let effort = effectiveComposerEffort
            let fastMode: Bool? = effectiveComposerSupportsFastMode ? effectiveComposerFastMode : nil
            let mode = OrbitMacComposerLogic.normalizePermissionMode(draftMode)
            let workspaceId = composerParity.draftWorkspaceId
            let profileId = composerParity.draftProfileId
            let desktop = session?.desktop

            let req = FfiCreateSessionRequest(
                hostId: hostId,
                cwd: cwd,
                extraDirs: [],
                provider: provider,
                acpAgentId: acpAgentId,
                model: model,
                effort: effort,
                fastMode: fastMode,
                mode: mode,
                initialPrompt: trimmed,
                initialDisplayPrompt: trimmed,
                initialBadges: [],
                worktreeBranch: nil,
                workspaceId: workspaceId,
                handle: nil,
                autoCluster: nil,
                accountSlotId: nil
            )
            let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                if let desktop {
                    return desktop.createSessionWithProfile(req: req, profileId: profileId)
                }
                return core.createSession(req: req)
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
            _ = try await dispatchPromptRespectingActiveTurnBehavior(
                to: scope,
                prompt: trimmed,
                displayPrompt: trimmed,
                badges: [],
                steerOverride: nil,
                core: core
            )
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription)
        }
    }

    /// Scans active/attention sessions awaiting permission for newly arrived pending approvals and
    /// fires `onNewPendingApproval` once per `requestId`. Coalesced with rescan support so concurrent
    /// arrivals never drop, skips fresh unchanged `(hostId, agentId, latestSeq)`, and pulls bounded
    /// `turnLimit: 1` deltas when unpooled or stale.
    public func dispatchNewApprovalNotificationsIfNeeded() {
        guard (onNotificationEvent != nil || onNewPendingApproval != nil), let core = session?.core else { return }
        if approvalNotificationTask != nil {
            pendingApprovalNotificationRescan = true
            return
        }

        approvalNotificationGeneration &+= 1
        let runGen = approvalNotificationGeneration
        approvalNotificationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.approvalNotificationGeneration == runGen {
                    self.approvalNotificationTask = nil
                }
            }
            repeat {
                self.pendingApprovalNotificationRescan = false
                guard !Task.isCancelled, self.session != nil else { return }

                var candidates: [(hostId: String, agentId: String, title: String, latestSeq: UInt64)] = []
                if let scope = self.activeScope {
                    let activeHasPending = self.activeStageStore?.pendingPermissions.isEmpty == false
                        || self.activeAgent?.isAwaitingPermission == true
                    if activeHasPending {
                        let seq = max(self.activeStageStore?.latestSeq ?? 0, self.activeAgent?.latestSeq ?? 0)
                        candidates.append((scope.hostId, scope.agentId, self.activeAgent?.title ?? scope.agentId, seq))
                    }
                }
                for item in (self.fleet.sidebar?.needsAttention ?? []).prefix(4) where item.agent.isAwaitingPermission {
                    if !candidates.contains(where: { $0.hostId == item.hostId && $0.agentId == item.agent.agentId }) {
                        candidates.append((item.hostId, item.agent.agentId, item.agent.title, item.agent.latestSeq))
                    }
                }

                let unchecked = candidates.filter { entry in
                    let key = "\(entry.hostId)::\(entry.agentId)"
                    return entry.latestSeq == 0 || (self.lastCheckedApprovalSeqByScope[key] ?? 0) < entry.latestSeq
                }
                for entry in unchecked {
                    guard !Task.isCancelled, self.session != nil else { return }
                    let scope = OrbitSessionScopeKey(hostId: entry.hostId, agentId: entry.agentId)
                    let pendingItems: [FfiTimelineItem]
                    let resolvedLatestSeq: UInt64
                    if let cachedStore = self.stagePool.existingStore(for: scope),
                       cachedStore.stage != nil,
                       !cachedStore.needsRefresh,
                       cachedStore.latestSeq >= entry.latestSeq {
                        pendingItems = cachedStore.pendingPermissions
                        resolvedLatestSeq = cachedStore.latestSeq
                    } else {
                        let delta: FfiAgentStageDelta = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            core.agentStageDeltaRequest(
                                req: FfiAgentStageDeltaRequest(
                                    hostId: entry.hostId,
                                    agentId: entry.agentId,
                                    sinceRevision: 0,
                                    sinceAuxRevision: nil,
                                    turnLimit: 1,
                                    sinceWindowStartTurnIndex: nil
                                )
                            )
                        }
                        guard !Task.isCancelled, self.session != nil else { return }
                        pendingItems = delta.pendingPermissions
                        resolvedLatestSeq = delta.latestSeq
                    }

                    // Only stamp `lastCheckedApprovalSeqByScope` once we actually observed permissions
                    // or caught up to `entry.latestSeq`, avoiding premature poisoning before timeline catchup.
                    if entry.latestSeq > 0 && (!pendingItems.isEmpty || resolvedLatestSeq >= entry.latestSeq) {
                        let key = "\(entry.hostId)::\(entry.agentId)"
                        self.lastCheckedApprovalSeqByScope[key] = max(entry.latestSeq, resolvedLatestSeq)
                        if self.lastCheckedApprovalSeqByScope.count > 128 {
                            self.lastCheckedApprovalSeqByScope.removeAll()
                            self.lastCheckedApprovalSeqByScope[key] = max(entry.latestSeq, resolvedLatestSeq)
                        }
                    }

                    for item in pendingItems {
                        if case let .permissionRequest(_, requestId, title, commandOrPath, detail, allowedDecisions, resolvedDecision, guardianAssessment, planApproval, _, _) = item,
                           resolvedDecision == nil,
                           !requestId.isEmpty,
                           !self.notifiedApprovalRequestIds.contains(requestId) {
                            self.recordNotifiedApprovalId(requestId)
                            let body = commandOrPath.isEmpty ? title : "\(title): \(commandOrPath)"
                            let isPlan = planApproval != nil
                                || OrbitPlanApprovalLogic.isPlanApprovalPermission(
                                    title: title,
                                    commandOrPath: commandOrPath,
                                    toolName: Self.extractToolName(from: detail),
                                    argumentsJson: Self.extractToolArgumentsJson(from: detail)
                                )
                            let assessedRisk = Self.resolveEffectivePermissionRisk(
                                guardianAssessment: guardianAssessment,
                                title: title,
                                commandOrPath: commandOrPath,
                                toolName: Self.extractToolName(from: detail)
                            )
                            let humanOnly = guardianAssessment?.decision == .requireHuman
                            let allowToken = Self.resolveWireAllowDecision(from: allowedDecisions)
                            let denyToken = Self.resolveWireDenyDecision(from: allowedDecisions)
                            let payload = OrbitMacNotificationPayload(
                                trigger: .approval,
                                hostId: entry.hostId,
                                agentId: entry.agentId,
                                title: entry.title,
                                body: body,
                                permissionRequestId: requestId,
                                isPlanApproval: isPlan,
                                humanOnly: humanOnly,
                                riskLevel: assessedRisk,
                                allowDecision: allowToken,
                                denyDecision: denyToken,
                                tag: "approval:\(requestId)"
                            )
                            self.onNotificationEvent?(payload)
                            self.onNewPendingApproval?(entry.hostId, entry.agentId, requestId, entry.title, body)
                        }
                    }
                }
            } while self.pendingApprovalNotificationRescan
        }
    }

    private func recordNotifiedApprovalId(_ requestId: String) {
        if notifiedApprovalRequestIds.insert(requestId).inserted {
            notifiedApprovalOrder.append(requestId)
            // Keep the newest 128 IDs when exceeding 256 so active approvals never re-notify.
            if notifiedApprovalOrder.count > 256 {
                let dropCount = notifiedApprovalOrder.count - 128
                for oldId in notifiedApprovalOrder.prefix(dropCount) {
                    notifiedApprovalRequestIds.remove(oldId)
                }
                notifiedApprovalOrder.removeFirst(dropCount)
            }
        }
    }

    /// Resolves a specific permission request on any host/agent (used by interactive notifications & HUD).
    public func resolveApproval(hostId: String, agentId: String, requestId: String, decision: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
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
            self.syncDerivedActiveState()
        }
    }

    /// Resolves the first pending approval for `(hostId, agentId)` directly from the MenuBar HUD
    /// without forcing the user to switch spaces or open the main workspace window.
    public func resolveFirstPendingApproval(hostId: String, agentId: String, decision: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            let delta: FfiAgentStageDelta = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.agentStageDeltaRequest(
                    req: FfiAgentStageDeltaRequest(
                        hostId: hostId,
                        agentId: agentId,
                        sinceRevision: 0,
                        sinceAuxRevision: nil,
                        turnLimit: 1,
                        sinceWindowStartTurnIndex: nil
                    )
                )
            }
            guard let self, self.session != nil else { return }
            for item in delta.pendingPermissions {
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

    public func refreshSettingsAndAutomations(
        for section: OrbitMacSettingsSection? = nil,
        hostId explicitHostId: String? = nil
    ) async {
        guard let core = session?.core, let desktop = session?.desktop else { return }
        settingsRefreshGeneration &+= 1
        let gen = settingsRefreshGeneration
        let targetHostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId

        let wantAll = section == nil
        let wantSshHosts = wantAll || section == .hosts || section == .relay
        let wantCloudSync = wantAll || section == .cloudSync || section == .general
        let wantHostDetail = targetHostId != nil
        let wantPlugins = wantAll || section == .plugins
        let wantSandbox = wantAll || section == .sandbox
        let wantRouting = wantAll || section == .routing
        let wantVoice = wantAll || section == .voice
        let wantHarnesses = wantAll || section == .providers || section == .routing

        await withTaskGroup(of: Void.self) { group in
            if wantSshHosts {
                group.addTask { @MainActor in
                    let hosts: [FfiSshHostItem] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                        (try? desktop.listSshHosts()) ?? []
                    }
                    guard self.settingsRefreshGeneration == gen else { return }
                    if self.sshHosts != hosts { self.sshHosts = hosts }
                }
            }
            if wantCloudSync {
                group.addTask { @MainActor in
                    let sync: FfiCloudSyncStatus = await OrbitCoreExecutor.shared.run(lane: .utility) {
                        core.cloudSyncStatus()
                    }
                    guard self.settingsRefreshGeneration == gen else { return }
                    if self.cloudSyncStatus != sync { self.cloudSyncStatus = sync }
                }
            }
            if let hostId = targetHostId {
                if wantHostDetail {
                    group.addTask { @MainActor in
                        await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                    }
                }
                if wantPlugins {
                    group.addTask { @MainActor in
                        let plugins: [FfiInstalledPlugin] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.listPlugins(hostId: hostId)) ?? []
                        }
                        guard self.settingsRefreshGeneration == gen else { return }
                        if self.installedPluginsByHost[hostId] != plugins {
                            self.installedPluginsByHost[hostId] = plugins
                        }
                    }
                }
                if wantSandbox {
                    group.addTask { @MainActor in
                        let sandbox: FfiSandboxPolicy? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.getSandboxConfig(hostId: hostId)) ?? nil
                        }
                        guard self.settingsRefreshGeneration == gen else { return }
                        if self.sandboxPolicyByHost[hostId] != sandbox {
                            self.sandboxPolicyByHost[hostId] = sandbox
                        }
                    }
                }
                if wantRouting {
                    group.addTask { @MainActor in
                        let routing: String = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.getTaskRoutingPolicyJson(hostId: hostId)) ?? ""
                        }
                        guard self.settingsRefreshGeneration == gen else { return }
                        if self.taskRoutingPolicyJsonByHost[hostId] != routing {
                            self.taskRoutingPolicyJsonByHost[hostId] = routing
                        }
                    }
                }
                if wantVoice {
                    group.addTask { @MainActor in
                        let voice: String = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? desktop.getVoiceConfigJson(hostId: hostId)) ?? ""
                        }
                        guard self.settingsRefreshGeneration == gen else { return }
                        if self.voiceConfigJsonByHost[hostId] != voice {
                            self.voiceConfigJsonByHost[hostId] = voice
                        }
                    }
                }
                if wantHarnesses {
                    group.addTask { @MainActor in
                        let harnesses: String = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.listCliHarnessesJson(hostId: hostId, includeAcp: true)) ?? ""
                        }
                        guard self.settingsRefreshGeneration == gen else { return }
                        if self.cliHarnessesJsonByHost[hostId] != harnesses {
                            self.cliHarnessesJsonByHost[hostId] = harnesses
                        }
                    }
                }
            }
        }
        syncDerivedActiveState()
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
            let count = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.applyRelayToFleet(rawRelayUrl: trimmed)
            }
            showToast("\(OrbitL10n.tr("Updated relay on")) \(count) \(OrbitL10n.tr("host(s)"))")
            await refreshFleetAndActiveStage()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    // MARK: - Store-Persisted Cloud Sync OAuth Device-Code Flow

    public var activeCloudAuthFlow: FfiCloudAuthFlowStart? {
        get { ui.activeCloudAuthFlow }
        set { ui.activeCloudAuthFlow = newValue }
    }

    private static func validatedCloudAuthWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty,
              url.user == nil,
              url.password == nil else {
            return nil
        }
        return url
    }

    public func startCloudSyncAuthFlow(
        provider: FfiCloudAuthProvider,
        serverUrlOverride: String? = nil,
        openBrowser: Bool = true
    ) async {
        guard let core = session?.core else { return }
        let trimmedOverride = serverUrlOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedOverride = (trimmedOverride?.isEmpty == false) ? trimmedOverride : nil
        ui.isStartingCloudAuthFlow = true
        ui.cloudAuthLastError = nil
        defer { ui.isStartingCloudAuthFlow = false }

        do {
            let flow = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncStartAuthFlow(
                    provider: provider,
                    serverUrlOverride: resolvedOverride
                )
            }
            guard session != nil else { return }
            adoptCloudSyncAuthFlow(flow, serverUrlOverride: resolvedOverride)
            if openBrowser {
                if let url = Self.validatedCloudAuthWebURL(flow.authorizeUrl) {
                    NSWorkspace.shared.open(url)
                } else {
                    ui.cloudAuthLastError = OrbitL10n.tr(
                        "Blocked unsafe verification URL (only http/https URLs without credentials are allowed)."
                    )
                }
            }
        } catch {
            ui.cloudAuthLastError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func adoptCloudSyncAuthFlow(
        _ flow: FfiCloudAuthFlowStart,
        serverUrlOverride: String? = nil
    ) {
        ui.cloudAuthPollTask?.cancel()
        ui.cloudAuthCountdownTask?.cancel()
        let trimmedOverride = serverUrlOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedOverride = (trimmedOverride?.isEmpty == false) ? trimmedOverride : nil

        ui.activeCloudAuthFlow = flow
        ui.cloudAuthServerUrlOverride = resolvedOverride
        ui.cloudAuthFlowExpiresAt = Date().addingTimeInterval(TimeInterval(flow.expiresInSecs))
        ui.cloudAuthRemainingSeconds = Int(flow.expiresInSecs)
        ui.cloudAuthLastError = nil

        ui.cloudAuthCountdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.ui.activeCloudAuthFlow?.flowId == flow.flowId else { return }
                if let exp = self.ui.cloudAuthFlowExpiresAt {
                    let remaining = max(0, Int(exp.timeIntervalSinceNow.rounded(.up)))
                    self.ui.cloudAuthRemainingSeconds = remaining
                    if remaining == 0 {
                        self.cancelCloudSyncAuthFlow()
                        self.ui.cloudAuthLastError = OrbitL10n.tr("Sign-in session expired. Please try again.")
                        return
                    }
                }
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
            }
        }

        ui.cloudAuthPollTask = Task { @MainActor [weak self] in
            var intervalSecs = max(UInt64(2), flow.intervalSecs)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: intervalSecs * 1_000_000_000)
                } catch {
                    return
                }
                guard let self,
                      !Task.isCancelled,
                      let core = self.session?.core,
                      self.ui.activeCloudAuthFlow?.flowId == flow.flowId else {
                    return
                }
                do {
                    let poll = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.cloudSyncPollAuthFlow(
                            flowId: flow.flowId,
                            pollSecret: flow.pollSecret,
                            serverUrlOverride: resolvedOverride
                        )
                    }
                    guard !Task.isCancelled,
                          self.session != nil,
                          self.ui.activeCloudAuthFlow?.flowId == flow.flowId else {
                        return
                    }
                    switch poll.status {
                    case .pending:
                        if let nextInt = poll.intervalSecs, nextInt > 0 {
                            intervalSecs = max(UInt64(2), nextInt)
                        }
                    case .slowDown:
                        intervalSecs = min(UInt64(30), (poll.intervalSecs ?? intervalSecs) + 5)
                    case .authorized:
                        self.cancelCloudSyncAuthFlow()
                        if let nextStatus = poll.syncStatus {
                            self.cloudSyncStatus = nextStatus
                        }
                        await self.reconcileAfterCloudSyncCompletion()
                        self.showToast(OrbitL10n.tr("Signed in to Orbit Cloud Sync"), style: .success)
                        return
                    case .expired:
                        self.cancelCloudSyncAuthFlow()
                        self.ui.cloudAuthLastError = poll.error ?? OrbitL10n.tr("Sign-in session expired.")
                        return
                    case .denied:
                        self.cancelCloudSyncAuthFlow()
                        self.ui.cloudAuthLastError = poll.error ?? OrbitL10n.tr("Sign-in was denied.")
                        return
                    }
                } catch {
                    self.cancelCloudSyncAuthFlow()
                    self.ui.cloudAuthLastError = error.localizedDescription
                    return
                }
            }
        }
    }

    public func cancelCloudSyncAuthFlow() {
        ui.cancelActiveCloudAuthFlow()
    }

    public func triggerCloudSyncNow() async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncNow()
            }
            await reconcileAfterCloudSyncCompletion()
            showToast(OrbitL10n.tr("Cloud Sync completed"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func refreshActiveHostQuotas(hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.refreshQuotas(hostId: hostId)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
    }

    public func setPluginEnabled(
        pluginId: String,
        enabled: Bool,
        hostId explicitHostId: String? = nil
    ) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setPluginEnabled(hostId: hostId, pluginId: pluginId, enabled: enabled)
            }
            let refreshed = await OrbitCoreExecutor.shared.run(lane: .utility) {
                (try? core.listPlugins(hostId: hostId)) ?? []
            }
            installedPluginsByHost[hostId] = refreshed
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func controlGoalRun(hostId explicitHostId: String? = nil, goalId: String, action: FfiGoalControlAction) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: action)
            }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func toggleSchedulePaused(_ schedule: FfiScheduleSpec, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        let shouldPause = schedule.status == .active
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            if shouldPause {
                core.pauseSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
            } else {
                core.resumeSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
            }
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
    }

    public func runScheduleOnce(_ schedule: FfiScheduleSpec, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.runScheduleOnce(hostId: hostId, scheduleId: schedule.scheduleId)
        }
        showToast("\(OrbitL10n.tr("Triggered schedule")) \(schedule.name)")
    }

    public func unarchiveAgent(agentId: String, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.unarchiveAgent(hostId: hostId, agentId: agentId)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
        await refreshFleetAndActiveStage()
        showToast(OrbitL10n.tr("Restored archived session"))
    }

    public func saveTaskRoutingPolicyJson(_ json: String, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateTaskRoutingPolicyJson(hostId: hostId, policyJson: json)
            }
            taskRoutingPolicyJsonByHost[hostId] = updated
            showToast(OrbitL10n.tr("Updated Task Routing policy"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func saveVoiceConfigJson(_ json: String, hostId explicitHostId: String? = nil) async {
        guard let desktop = session?.desktop,
              let hostId = Self.nonEmptyHostId(explicitHostId) ?? effectiveSettingsHostId else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateVoiceConfigJson(hostId: hostId, configJson: json)
            }
            voiceConfigJsonByHost[hostId] = updated
            showToast(OrbitL10n.tr("Updated Voice configuration"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    // MARK: - Sidebar Preferences, Project Management & Conversation Actions (Tauri Parity)

    /// Returns `true` if `fleet.sort` or `fleet.filter` changed during hydration.
    @discardableResult
    func hydrateSidebarUiPreferences(core: OrbitMobileCore) async -> Bool {
        if inFlightUiPreferenceWrites > 0 {
            pendingUiPreferencesHydrationAfterWrite = true
            return false
        }
        let genBefore = uiPreferencesMutationGeneration
        let fetched: (
            prefs: FfiClientUiPreferences,
            rawJson: String,
            primaryRouter: FfiPrimaryRouterSelection?
        ) = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (core.uiPreferences(), core.uiPreferencesJson(), core.getPrimaryRouterSelection())
        }
        guard session != nil else { return false }
        if inFlightUiPreferenceWrites > 0 || uiPreferencesMutationGeneration != genBefore {
            pendingUiPreferencesHydrationAfterWrite = true
            return false
        }

        // Hydrate APP-level primary router selection (`primary_router_selection` in client_kv / Cloud Vault).
        let syncedPrimaryHostId = fetched.primaryRouter?.hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPrimaryHostId = (syncedPrimaryHostId?.isEmpty == false) ? syncedPrimaryHostId : nil
        if sidebarPrefs.primaryRouterHostId != normalizedPrimaryHostId {
            sidebarPrefs.primaryRouterHostId = normalizedPrimaryHostId
        }

        let prefs = fetched.prefs
        // Never clobber existing local `UserDefaults` with empty uninitialized core defaults (`updatedAtMs == 0`).
        guard prefs.updatedAtMs > 0 else {
            return false
        }

        var queryParamsChanged = false
        if fleet.sort != prefs.sidebarSortMode {
            fleet.sort = prefs.sidebarSortMode
            queryParamsChanged = true
        }
        if fleet.filter != prefs.sidebarFilterMode {
            fleet.filter = prefs.sidebarFilterMode
            queryParamsChanged = true
        }
        let nextCollapsedProjects = Set(prefs.collapsedProjectIds)
        if collapsedProjectIds != nextCollapsedProjects {
            collapsedProjectIds = nextCollapsedProjects
        }
        let nextCollapsedWorkspaces = Set(prefs.collapsedWorkspaceIds)
        if collapsedWorkspaceIds != nextCollapsedWorkspaces {
            collapsedWorkspaceIds = nextCollapsedWorkspaces
        }
        applyExtendedUiPreferences(prefs, rawJson: fetched.rawJson)
        applyComposerUiPreferences(prefs)
        return queryParamsChanged
    }

    /// Serializes UI preference writes in strict FIFO order so rapid sort/filter/collapse toggles
    /// can never execute out of order on a multi-slot executor queue or flicker via stale notifications.
    func enqueueUiPreferencesWrite(
        patch: FfiClientUiPreferencesPatch,
        refreshSidebarAfter: Bool
    ) {
        guard let core = session?.core else { return }
        uiPreferencesMutationGeneration &+= 1
        let capturedSessionGen = sessionGeneration
        if refreshSidebarAfter {
            pendingSidebarRefreshAfterUiPrefsWrite = true
        }
        inFlightUiPreferenceWrites += 1
        let previous = uiPreferencesWriteTailTask
        let lane: OrbitCoreLane = refreshSidebarAfter ? .userInitiated : .utility
        let next = Task { @MainActor [weak self] in
            if let previous { await previous.value }
            guard let self, !Task.isCancelled, self.sessionGeneration == capturedSessionGen else { return }
            await OrbitCoreExecutor.shared.run(lane: lane) {
                _ = try? core.updateUiPreferences(patch: patch)
            }
            guard !Task.isCancelled, self.sessionGeneration == capturedSessionGen else { return }
            self.inFlightUiPreferenceWrites = max(0, self.inFlightUiPreferenceWrites - 1)
            if self.inFlightUiPreferenceWrites == 0 {
                self.uiPreferencesWriteTailTask = nil
                var shouldRefreshSidebar = self.pendingSidebarRefreshAfterUiPrefsWrite
                self.pendingSidebarRefreshAfterUiPrefsWrite = false
                if self.pendingUiPreferencesHydrationAfterWrite, self.session != nil {
                    self.pendingUiPreferencesHydrationAfterWrite = false
                    let queryChanged = await self.hydrateSidebarUiPreferences(core: core)
                    if queryChanged {
                        shouldRefreshSidebar = true
                    }
                }
                if shouldRefreshSidebar, self.session != nil {
                    await self.fleet.refreshSidebar(core: core)
                }
            }
        }
        uiPreferencesWriteTailTask = next
    }

    public func setSidebarSort(_ sort: FfiSidebarProjectSort) {
        guard fleet.sort != sort else { return }
        fleet.sort = sort
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(sidebarSortMode: sort),
            refreshSidebarAfter: true
        )
    }

    public func setSidebarFilter(_ filter: FfiSidebarThreadFilter) {
        guard fleet.filter != filter else { return }
        fleet.filter = filter
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(sidebarFilterMode: filter),
            refreshSidebarAfter: true
        )
    }

    public func isProjectCollapsed(_ project: FfiSidebarProjectGroup) -> Bool {
        if fleet.filter == .activeUnread {
            return false
        }
        return collapsedProjectIds.contains(project.id)
    }

    public func toggleProjectCollapsed(_ projectId: String) {
        let nextCollapsed: Bool
        if collapsedProjectIds.contains(projectId) {
            collapsedProjectIds.remove(projectId)
            nextCollapsed = false
        } else {
            collapsedProjectIds.insert(projectId)
            nextCollapsed = true
        }
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(collapsedProjectIds: [projectId: nextCollapsed]),
            refreshSidebarAfter: false
        )
    }

    public func setAllProjectsCollapsed(_ projectIds: [String], collapsed: Bool) {
        guard !projectIds.isEmpty else { return }
        var patchMap: [String: Bool] = [:]
        var changed = false
        for id in projectIds {
            if collapsed {
                if collapsedProjectIds.insert(id).inserted { changed = true }
            } else {
                if collapsedProjectIds.remove(id) != nil { changed = true }
            }
            patchMap[id] = collapsed
        }
        guard changed else { return }
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(collapsedProjectIds: patchMap),
            refreshSidebarAfter: false
        )
    }

    public func toggleWorkspaceCollapsed(_ workspaceId: String) {
        let nextCollapsed: Bool
        if collapsedWorkspaceIds.contains(workspaceId) {
            collapsedWorkspaceIds.remove(workspaceId)
            nextCollapsed = false
        } else {
            collapsedWorkspaceIds.insert(workspaceId)
            nextCollapsed = true
        }
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(collapsedWorkspaceIds: [workspaceId: nextCollapsed]),
            refreshSidebarAfter: false
        )
    }

    public func setProjectShowMore(_ projectId: String, expanded: Bool) {
        if expanded {
            if !expandedMoreProjectIds.contains(projectId) {
                expandedMoreProjectIds.insert(projectId)
            }
        } else {
            if expandedMoreProjectIds.contains(projectId) {
                expandedMoreProjectIds.remove(projectId)
            }
        }
    }

    @discardableResult
    public func addProjectDirectory(hostId: String, directory: String, name: String? = nil) async -> Bool {
        guard !hostId.isEmpty,
              !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let core = session?.core else { return false }
        // Preserve trailing spaces on valid POSIX paths (apps/AGENTS.md §3).
        let explicitName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = explicitName.isEmpty ? OrbitPathLogic.basename(directory) : explicitName
        let displayName = resolvedName.isEmpty ? directory : resolvedName
        do {
            let created: FfiClientProject = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.upsertProject(
                    projectId: nil,
                    hostId: hostId,
                    name: displayName,
                    directories: [directory]
                )
            }
            guard session != nil else { return false }

            // Unhide every key variant (canonical `hostId::norm`, legacy `proj:hostId::norm`, raw,
            // and `projectId`) and uncollapse the added project, mirroring Tauri `addProjectDirectory`.
            var keysToUnhide = OrbitMacSidebarPresentation.projectHiddenKeyCandidates(
                hostId: hostId,
                primaryCwd: directory,
                projectId: created.projectId
            )
            if let createdPrimary = created.directories.first, !createdPrimary.isEmpty {
                keysToUnhide.formUnion(
                    OrbitMacSidebarPresentation.projectHiddenKeyCandidates(
                        hostId: hostId,
                        primaryCwd: createdPrimary,
                        projectId: created.projectId
                    )
                )
            }
            var hiddenPatch: [String: Bool] = [:]
            for key in keysToUnhide {
                sidebarPrefs.hiddenProjectKeys.remove(key)
                hiddenPatch[key] = false
            }
            collapsedProjectIds.remove(created.projectId)
            enqueueUiPreferencesWrite(
                patch: FfiClientUiPreferencesPatch(
                    collapsedProjectIds: [created.projectId: false],
                    hiddenProjectKeys: hiddenPatch.isEmpty ? nil : hiddenPatch
                ),
                refreshSidebarAfter: true
            )

            await fleet.refreshOverview(core: core)
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()
            startNewSessionDraft(hostId: hostId, cwd: created.directories.first ?? directory)
            showToast("\(OrbitL10n.tr("Add Project")): \(displayName)", style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func removePinnedProject(projectId: String) async {
        guard let core = session?.core else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.removeProject(projectId: projectId)
            }
            guard session != nil else { return }
            await fleet.refreshSidebar(core: core)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func listRemoteDirectory(hostId: String, path: String?) async -> FfiDirectoryListing? {
        guard let core = session?.core else { return nil }
        return await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? core.listDirectoryConfirmed(hostId: hostId, path: path)
        }
    }

    public func archiveConversation(hostId: String, agentId: String) {
        guard let core = session?.core else { return }
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let wasSelected = activeScope == targetScope
        let nextSibling = wasSelected ? nextSiblingSessionAfterRemoving(hostId: hostId, agentId: agentId) : nil
        let title = conversationTitle(hostId: hostId, agentId: agentId)
        let draftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
        let savedDraftText = composer.cachedDraftText(forKey: draftKey)
        let savedAttachments = attachmentsByDraftKey[draftKey] ?? []
        let savedRichAttachments = composerParity.richAttachmentsByDraftKey[draftKey] ?? []

        recordPendingArchiveUndo(
            OrbitMacPendingArchiveUndoRecord(
                hostId: hostId,
                agentId: agentId,
                title: title,
                draftKey: draftKey,
                savedDraftText: savedDraftText,
                savedAttachments: savedAttachments,
                savedRichAttachments: savedRichAttachments,
                archivedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
        )

        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.archiveAgent(hostId: hostId, agentId: agentId)
            }
            guard let self, self.session != nil else { return }
            self.stagePool.evict(targetScope)
            self.cleanupInspectorResources(for: targetScope)
            self.attachmentsByDraftKey.removeValue(forKey: draftKey)
            self.composerParity.richAttachmentsByDraftKey.removeValue(forKey: draftKey)
            self.composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
            self.lastCheckedApprovalSeqByScope.removeValue(forKey: "\(hostId)::\(agentId)")
            if wasSelected {
                if let nextSibling {
                    self.selectSession(hostId: nextSibling.hostId, agentId: nextSibling.agentId)
                } else {
                    self.startNewSessionDraft(hostId: hostId)
                }
            }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.syncDerivedActiveState()
            self.showToast(
                OrbitL10n.fmt("Archived %@", title),
                style: .info,
                actionLabel: OrbitL10n.tr("Undo"),
                actionKind: .undoArchive,
                durationSeconds: 8.0
            )
        }
    }

    public func setConversationPinned(hostId: String, agentId: String, pinned: Bool) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.setAgentPinned(hostId: hostId, agentId: agentId, pinned: pinned)
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshSidebar(core: core)
        }
    }

    public func setConversationUnread(hostId: String, agentId: String, unread: Bool) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                if unread {
                    core.markAgentUnread(hostId: hostId, agentId: agentId)
                } else {
                    core.markAgentRead(hostId: hostId, agentId: agentId)
                }
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshSidebar(core: core)
        }
    }

    public func reconnectHost(hostId: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.connectHost(hostId: hostId)
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshOverview(core: core)
            await self.fleet.refreshSidebar(core: core)
        }
    }
}
