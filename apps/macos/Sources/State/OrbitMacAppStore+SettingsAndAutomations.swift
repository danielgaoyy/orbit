import AppKit
import Foundation

// MARK: - MenuBar Approvals (Fail-Safe Gate), 16-Section Settings, Cloud Sync & Automations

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

    public func installedPlugins(forHostId hostId: String?) -> [FfiInstalledPlugin] {
        guard let hid = Self.nonEmptyTrimmed(hostId) ?? effectiveSettingsHostId else { return [] }
        return installedPluginsByHost[hid] ?? []
    }

    public func sandboxPolicy(forHostId hostId: String?) -> FfiSandboxPolicy? {
        guard let hid = Self.nonEmptyTrimmed(hostId) ?? effectiveSettingsHostId else { return nil }
        return sandboxPolicyByHost[hid]
    }

    public func taskRoutingPolicyJson(forHostId hostId: String?) -> String {
        guard let hid = Self.nonEmptyTrimmed(hostId) ?? effectiveSettingsHostId else { return "" }
        return taskRoutingPolicyJsonByHost[hid] ?? ""
    }

    public func voiceConfigJson(forHostId hostId: String?) -> String {
        guard let hid = Self.nonEmptyTrimmed(hostId) ?? effectiveSettingsHostId else { return "" }
        return voiceConfigJsonByHost[hid] ?? ""
    }

    public func cliHarnessesJson(forHostId hostId: String?) -> String {
        guard let hid = Self.nonEmptyTrimmed(hostId) ?? effectiveSettingsHostId else { return "" }
        return cliHarnessesJsonByHost[hid] ?? ""
    }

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
            if notifiedApprovalOrder.count > 256 {
                let dropCount = notifiedApprovalOrder.count - 128
                for oldId in notifiedApprovalOrder.prefix(dropCount) {
                    notifiedApprovalRequestIds.remove(oldId)
                }
                notifiedApprovalOrder.removeFirst(dropCount)
            }
        }
    }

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

    /// Resolves the first safe pending approval for `(hostId, agentId)` from the MenuBar HUD:
    /// skips `planApproval` and high/critical/`requireHuman` approvals on blind approve (focusing
    /// the session for human visual review instead), and maps allow/deny tokens via `allowedDecisions`.
    public func resolveFirstPendingApproval(hostId: String, agentId: String, decision: String) {
        guard let core = session?.core else { return }
        let normDecision = decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isApproveAction = normDecision == "allow"
            || normDecision == "allow_once"
            || normDecision == "accept"
            || normDecision == "approve"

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

            var skippedRequiresHumanReview = false
            for item in delta.pendingPermissions {
                guard case let .permissionRequest(
                    _,
                    requestId,
                    title,
                    commandOrPath,
                    detail,
                    allowedDecisions,
                    resolvedDecision,
                    guardianAssessment,
                    planApproval,
                    _,
                    _
                ) = item,
                      resolvedDecision == nil,
                      !requestId.isEmpty else {
                    continue
                }

                let toolName = Self.extractToolName(from: detail)
                let argsJson = Self.extractToolArgumentsJson(from: detail)
                let isPlan = planApproval != nil
                    || OrbitPlanApprovalLogic.isPlanApprovalPermission(
                        title: title,
                        commandOrPath: commandOrPath,
                        toolName: toolName,
                        argumentsJson: argsJson
                    )
                let assessedRisk = Self.resolveEffectivePermissionRisk(
                    guardianAssessment: guardianAssessment,
                    title: title,
                    commandOrPath: commandOrPath,
                    toolName: toolName
                )
                let requiresHuman = isPlan
                    || guardianAssessment?.decision == .requireHuman
                    || assessedRisk == .high
                    || assessedRisk == .critical

                if isPlan || (isApproveAction && requiresHuman) {
                    skippedRequiresHumanReview = true
                    continue
                }

                let wireDecision: String = {
                    if isApproveAction {
                        return Self.resolveWireAllowDecision(from: allowedDecisions) ?? "allow"
                    }
                    return Self.resolveWireDenyDecision(from: allowedDecisions) ?? "deny"
                }()

                self.resolveApproval(
                    hostId: hostId,
                    agentId: agentId,
                    requestId: requestId,
                    decision: wireDecision
                )
                self.showToast(
                    isApproveAction
                        ? OrbitL10n.tr("Approved tool request")
                        : OrbitL10n.tr("Denied tool request"),
                    style: isApproveAction ? .success : .info
                )
                return
            }

            if skippedRequiresHumanReview {
                self.selectSession(hostId: hostId, agentId: agentId)
                NSApp?.activate(ignoringOtherApps: true)
                self.showToast(
                    OrbitL10n.tr("High-risk or plan approval requires review in session"),
                    style: .warning
                )
            } else {
                self.showToast(OrbitL10n.tr("Approval already resolved"))
            }
        }
    }

    // MARK: - 16-Section Settings & Automations Hydration

    private func nextSettingsRefreshGeneration(
        resource: String,
        hostId: String? = nil
    ) -> (key: String, gen: UInt64) {
        let key = hostId.map { "\(resource)::\($0)" } ?? resource
        let next = (settingsRefreshGenerationByResource[key] ?? 0) &+ 1
        settingsRefreshGenerationByResource[key] = next
        return (key, next)
    }

    public func refreshSettingsAndAutomations(
        for section: OrbitMacSettingsSection? = nil,
        hostId explicitHostId: String? = nil
    ) async {
        guard let core = session?.core, let desktop = session?.desktop else { return }
        let targetHostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId

        let wantAll = section == nil
        let wantSshHosts = wantAll || section == .hosts || section == .relay
        let wantCloudSync = wantAll || section == .cloudSync || section == .general
        let wantHostDetail = targetHostId != nil
        let wantPlugins = wantAll || section == .plugins
        let wantSandbox = wantAll || section == .sandbox
        let wantRouting = wantAll || section == .routing
        let wantVoice = wantAll || section == .voice
        let wantHarnesses = wantAll || section == .providers || section == .routing

        let sshGen = wantSshHosts ? nextSettingsRefreshGeneration(resource: "sshHosts") : nil
        let cloudGen = wantCloudSync ? nextSettingsRefreshGeneration(resource: "cloudSync") : nil
        let pluginsGen = (targetHostId != nil && wantPlugins)
            ? nextSettingsRefreshGeneration(resource: "plugins", hostId: targetHostId) : nil
        let sandboxGen = (targetHostId != nil && wantSandbox)
            ? nextSettingsRefreshGeneration(resource: "sandbox", hostId: targetHostId) : nil
        let routingGen = (targetHostId != nil && wantRouting)
            ? nextSettingsRefreshGeneration(resource: "routing", hostId: targetHostId) : nil
        let voiceGen = (targetHostId != nil && wantVoice)
            ? nextSettingsRefreshGeneration(resource: "voice", hostId: targetHostId) : nil
        let harnessesGen = (targetHostId != nil && wantHarnesses)
            ? nextSettingsRefreshGeneration(resource: "harnesses", hostId: targetHostId) : nil

        await withTaskGroup(of: Void.self) { group in
            if let sshGen {
                group.addTask { @MainActor in
                    let hosts: [FfiSshHostItem] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                        (try? desktop.listSshHosts()) ?? []
                    }
                    guard self.session != nil,
                          self.settingsRefreshGenerationByResource[sshGen.key] == sshGen.gen else { return }
                    if self.sshHosts != hosts { self.sshHosts = hosts }
                }
            }
            if let cloudGen {
                group.addTask { @MainActor in
                    let sync: FfiCloudSyncStatus = await OrbitCoreExecutor.shared.run(lane: .utility) {
                        core.cloudSyncStatus()
                    }
                    guard self.session != nil,
                          self.settingsRefreshGenerationByResource[cloudGen.key] == cloudGen.gen else { return }
                    if self.cloudSyncStatus != sync { self.cloudSyncStatus = sync }
                }
            }
            if let hostId = targetHostId {
                if wantHostDetail {
                    group.addTask { @MainActor in
                        await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                    }
                }
                if let pluginsGen {
                    group.addTask { @MainActor in
                        let plugins: [FfiInstalledPlugin] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.listPlugins(hostId: hostId)) ?? []
                        }
                        guard self.session != nil,
                              self.settingsRefreshGenerationByResource[pluginsGen.key] == pluginsGen.gen else { return }
                        if self.installedPluginsByHost[hostId] != plugins {
                            self.installedPluginsByHost[hostId] = plugins
                        }
                    }
                }
                if let sandboxGen {
                    group.addTask { @MainActor in
                        let sandbox: FfiSandboxPolicy? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.getSandboxConfig(hostId: hostId)) ?? nil
                        }
                        guard self.session != nil,
                              self.settingsRefreshGenerationByResource[sandboxGen.key] == sandboxGen.gen else { return }
                        if self.sandboxPolicyByHost[hostId] != sandbox {
                            self.sandboxPolicyByHost[hostId] = sandbox
                        }
                    }
                }
                if let routingGen {
                    group.addTask { @MainActor in
                        let routing: String = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.getTaskRoutingPolicyJson(hostId: hostId)) ?? ""
                        }
                        guard self.session != nil,
                              self.settingsRefreshGenerationByResource[routingGen.key] == routingGen.gen else { return }
                        if self.taskRoutingPolicyJsonByHost[hostId] != routing {
                            self.taskRoutingPolicyJsonByHost[hostId] = routing
                        }
                    }
                }
                if let voiceGen {
                    group.addTask { @MainActor in
                        let voice: String = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? desktop.getVoiceConfigJson(hostId: hostId)) ?? ""
                        }
                        guard self.session != nil,
                              self.settingsRefreshGenerationByResource[voiceGen.key] == voiceGen.gen else { return }
                        if self.voiceConfigJsonByHost[hostId] != voice {
                            self.voiceConfigJsonByHost[hostId] = voice
                        }
                    }
                }
                if let harnessesGen {
                    group.addTask { @MainActor in
                        let harnesses: String = await OrbitCoreExecutor.shared.run(lane: .utility) {
                            (try? core.listCliHarnessesJson(hostId: hostId, includeAcp: true)) ?? ""
                        }
                        guard self.session != nil,
                              self.settingsRefreshGenerationByResource[harnessesGen.key] == harnessesGen.gen else { return }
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
        guard let core = session?.core, !ui.isStartingCloudAuthFlow else { return }
        let trimmedOverride = serverUrlOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedOverride = (trimmedOverride?.isEmpty == false) ? trimmedOverride : nil
        ui.isStartingCloudAuthFlow = true
        ui.cloudAuthLastError = nil
        defer { ui.isStartingCloudAuthFlow = false }

        do {
            let flow = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncStartAuthFlow(provider: provider, serverUrlOverride: resolvedOverride)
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
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.refreshQuotas(hostId: hostId)
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
    }

    public func setPluginEnabled(
        pluginId: String,
        enabled: Bool,
        hostId explicitHostId: String? = nil
    ) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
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
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: action)
            }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func toggleSchedulePaused(_ schedule: FfiScheduleSpec, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
        let shouldPause = schedule.status == .active
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            if shouldPause {
                core.pauseSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
            } else {
                core.resumeSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
            }
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
    }

    public func runScheduleOnce(_ schedule: FfiScheduleSpec, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.runScheduleOnce(hostId: hostId, scheduleId: schedule.scheduleId)
        }
        showToast("\(OrbitL10n.tr("Triggered schedule")) \(schedule.name)")
    }

    public func unarchiveAgent(agentId: String, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.unarchiveAgent(hostId: hostId, agentId: agentId)
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
        await refreshFleetAndActiveStage()
        showToast(OrbitL10n.tr("Restored archived session"))
    }

    public func saveTaskRoutingPolicyJson(_ json: String, hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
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
              let hostId = Self.nonEmptyTrimmed(explicitHostId) ?? effectiveSettingsHostId else { return }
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
}
