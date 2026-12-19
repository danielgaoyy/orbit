import AppKit
import Foundation

// MARK: - Shell, Lifecycle, UI Preferences Sync, Notifications, Undo & Full Sidebar Parity

extension OrbitMacAppStore {
    // MARK: - Full Bidirectional UI Preferences Hydration & Persistence

    private struct DecodedExtraUiPrefs: Decodable {
        let custom_keybindings: [String: String]?
    }

    func applyExtendedUiPreferences(_ prefs: FfiClientUiPreferences, rawJson: String) {
        // 1. Sidebar extra prefs
        let nextHidden = Set(prefs.hiddenProjectKeys)
        if sidebarPrefs.hiddenProjectKeys != nextHidden {
            sidebarPrefs.hiddenProjectKeys = nextHidden
        }
        if sidebarPrefs.threadManualOrder != prefs.threadManualOrder {
            sidebarPrefs.threadManualOrder = prefs.threadManualOrder
        }
        let nextDismissed = Set(prefs.dismissedGoalIds)
        if sidebarPrefs.dismissedGoalIds != nextDismissed {
            sidebarPrefs.dismissedGoalIds = nextDismissed
        }
        var nextPaVisitsByHost: [String: UInt64] = [:]
        var maxPaVisit: UInt64 = 0
        for (hostId, rawMs) in prefs.paLastVisitMs where rawMs > 0 {
            let ms = UInt64(rawMs)
            nextPaVisitsByHost[hostId] = ms
            if ms > maxPaVisit { maxPaVisit = ms }
        }
        if sidebarPrefs.paLastVisitMsByHost != nextPaVisitsByHost {
            sidebarPrefs.paLastVisitMsByHost = nextPaVisitsByHost
        }
        if maxPaVisit > 0, sidebarPrefs.paLastVisitMs != maxPaVisit {
            sidebarPrefs.paLastVisitMs = maxPaVisit
        }

        // 2. Notification preferences (all 8 cross-device fields)
        let syncedNotify = OrbitNotificationDeliveryPreferences(
            notifyApproval: prefs.notifyOnApproval,
            notifyTurnComplete: prefs.notifyOnTurnComplete,
            notifyAgentError: prefs.notifyOnAgentError,
            notifyGoalFinished: prefs.notifyOnGoalFinished,
            soundEnabled: prefs.notifySoundEnabled,
            quietHours: OrbitNotificationQuietHours(
                enabled: prefs.notifyQuietHoursEnabled,
                startHour: Int(prefs.notifyQuietStartHour),
                endHour: Int(prefs.notifyQuietEndHour)
            )
        )
        if notifications.preferences != syncedNotify {
            notifications.preferences = syncedNotify
        }

        // 3. Locale (live reactive reload across SwiftUI & NSMenu)
        let trimmedLocale = prefs.locale.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLocale.isEmpty {
            let normalized = OrbitLocalizationState.normalizeLanguageCode(trimmedLocale)
            if OrbitLocalizationState.shared.preferredLanguage != normalized {
                OrbitLocalizationState.shared.setLanguage(normalized)
            }
        }

        // 4. Window preferences (themeMode, enterToSend, stepDisplayMode, worktree defaults)
        if let windowPrefs = windowPreferences {
            let syncedMode = OrbitAppearanceMode.fromStorage(prefs.themeMode)
            if !prefs.themeMode.isEmpty, windowPrefs.appearanceMode != syncedMode {
                windowPrefs.appearanceMode = syncedMode
            }
            if windowPrefs.sendOnEnter != prefs.enterToSend {
                windowPrefs.sendOnEnter = prefs.enterToSend
            }
            let mappedStep: OrbitMacWindowPreferences.StepDisplayMode = {
                switch prefs.stepDisplayMode {
                case .alwaysCollapsed: return .alwaysCollapsed
                case .expandActive: return .expandActive
                case .alwaysExpanded: return .alwaysExpanded
                }
            }()
            if windowPrefs.stepDisplayMode != mappedStep {
                windowPrefs.stepDisplayMode = mappedStep
            }
            if windowPrefs.defaultUseWorktree != prefs.defaultUseWorktree {
                windowPrefs.defaultUseWorktree = prefs.defaultUseWorktree
            }
            if !prefs.worktreeBranchPrefix.isEmpty, windowPrefs.worktreeBranchPrefix != prefs.worktreeBranchPrefix {
                windowPrefs.worktreeBranchPrefix = prefs.worktreeBranchPrefix
            }
        }

        // 5. Custom keybindings JSON (present in `uiPreferencesJson()`)
        if let data = rawJson.data(using: .utf8),
           let extra = try? JSONDecoder().decode(DecodedExtraUiPrefs.self, from: data),
           let rawBindings = extra.custom_keybindings {
            shortcuts.applySyncedBindings(rawBindings)
        }
    }

    /// Serialized FIFO JSON preference patch writer supporting ALL `ClientUiPreferencesPatch` fields
    /// (including notification toggles, quiet hours, and `custom_keybindings`).
    public func enqueueUiPreferencesJsonPatch(
        _ patch: [String: Any],
        refreshSidebarAfter: Bool = false
    ) {
        guard let core = session?.core else { return }
        guard JSONSerialization.isValidJSONObject(patch),
              let data = try? JSONSerialization.data(withJSONObject: patch, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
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
            let writeError: String? = await OrbitCoreExecutor.shared.run(lane: lane) {
                do {
                    _ = try core.updateUiPreferencesJson(patchJson: json)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
            guard !Task.isCancelled, self.sessionGeneration == capturedSessionGen else { return }
            if let writeError {
                self.lastActionError = writeError
            }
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

    /// One-time safe migration helper mirroring Tauri Desktop's `seedUiPreferences` flow:
    /// seeds ONLY unset fields in `client_ui_prefs_v2` at timestamp `1` (`only_if_unset = true`)
    /// so existing local macOS `UserDefaults` migrate cleanly into dual-path sync without ever
    /// overwriting newer synced remote preferences from Tauri, iOS, Android, HarmonyOS, or Cloud Vault.
    public func seedLocalUiPreferencesIfUnset(core: OrbitMobileCore) async {
        let patch = buildLocalUiPreferencesSeedPayload()
        guard !patch.isEmpty,
              JSONSerialization.isValidJSONObject(patch),
              let data = try? JSONSerialization.data(withJSONObject: patch, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            _ = try? core.seedUiPreferencesJson(patchJson: json)
        }
    }

    /// Pure JSON payload builder for `seedLocalUiPreferencesIfUnset` (also directly unit-testable).
    public func buildLocalUiPreferencesSeedPayload() -> [String: Any] {
        var patch: [String: Any] = [:]

        patch["sidebar_sort_mode"] = {
            switch fleet.sort {
            case .recent: return "recent"
            case .alphabetical: return "alphabetical"
            case .manual: return "manual"
            }
        }()
        patch["sidebar_filter_mode"] = {
            switch fleet.filter {
            case .all: return "all"
            case .activeUnread: return "active_unread"
            }
        }()
        if !collapsedProjectIds.isEmpty {
            patch["collapsed_project_ids"] = Dictionary(uniqueKeysWithValues: collapsedProjectIds.map { ($0, true) })
        }
        if !collapsedWorkspaceIds.isEmpty {
            patch["collapsed_workspace_ids"] = Dictionary(uniqueKeysWithValues: collapsedWorkspaceIds.map { ($0, true) })
        }
        if !sidebarPrefs.hiddenProjectKeys.isEmpty {
            patch["hidden_project_keys"] = Dictionary(uniqueKeysWithValues: sidebarPrefs.hiddenProjectKeys.map { ($0, true) })
        }
        if !sidebarPrefs.threadManualOrder.isEmpty {
            patch["thread_manual_order"] = sidebarPrefs.threadManualOrder
        }

        patch["active_turn_send_behavior"] = composer.deliveryMode.rawValue

        if draftMode != .plan {
            patch["default_session_mode"] = Self.wireSessionModeKey(draftMode)
        }
        patch["default_provider"] = Self.wireProviderKey(draftProvider)
        if !draftModelsByProvider.isEmpty {
            patch["default_model_by_provider"] = Dictionary(
                uniqueKeysWithValues: draftModelsByProvider.map { (Self.wireProviderKey($0.key), $0.value) }
            )
        }
        if !draftEffortsByProvider.isEmpty {
            patch["default_effort_by_provider"] = Dictionary(
                uniqueKeysWithValues: draftEffortsByProvider.map { (Self.wireProviderKey($0.key), Self.wireEffortKey($0.value)) }
            )
        }
        if !draftFastModeByProvider.isEmpty {
            patch["default_fast_mode_by_provider"] = Dictionary(
                uniqueKeysWithValues: draftFastModeByProvider.map { (Self.wireProviderKey($0.key), $0.value) }
            )
        }

        if let windowPrefs = windowPreferences {
            patch["theme_mode"] = windowPrefs.appearanceMode.rawValue
            patch["enter_to_send"] = windowPrefs.sendOnEnter
            patch["step_display_mode"] = windowPrefs.stepDisplayMode.rawValue
            patch["coalesce_exploration"] = windowPrefs.stepDisplayMode != .alwaysExpanded
            patch["default_use_worktree"] = windowPrefs.defaultUseWorktree
            patch["worktree_branch_prefix"] = windowPrefs.worktreeBranchPrefix
        }

        let currentLang = OrbitLocalizationState.shared.preferredLanguage
        patch["locale"] = currentLang == "zh-Hans" ? "zh-CN" : currentLang

        let notif = notifications.preferences
        patch["notify_on_approval"] = notif.notifyApproval
        patch["notify_on_turn_complete"] = notif.notifyTurnComplete
        patch["notify_on_agent_error"] = notif.notifyAgentError
        patch["notify_on_goal_finished"] = notif.notifyGoalFinished
        patch["notify_sound_enabled"] = notif.soundEnabled
        patch["notify_quiet_hours_enabled"] = notif.quietHours.enabled
        patch["notify_quiet_start_hour"] = notif.quietHours.startHour
        patch["notify_quiet_end_hour"] = notif.quietHours.endHour

        if !shortcuts.customBindings.isEmpty {
            patch["custom_keybindings"] = shortcuts.customBindings
        }
        if !sidebarPrefs.dismissedGoalIds.isEmpty {
            patch["dismissed_goal_ids_add"] = Array(sidebarPrefs.dismissedGoalIds)
        }
        if !sidebarPrefs.paLastVisitMsByHost.isEmpty {
            patch["pa_last_visit_ms"] = Dictionary(
                uniqueKeysWithValues: sidebarPrefs.paLastVisitMsByHost.map { ($0.key, Int64($0.value)) }
            )
        }
        return patch
    }

    /// Reconciles Cloud Sync status, cross-device UI preferences (`client_ui_prefs_v2`), APP-level
    /// `primary_router_selection`, fleet/sidebar state, and Personal Agent briefing immediately
    /// after OAuth sign-in, Device Link import, passphrase unlock, or manual `Sync Now`.
    public func reconcileAfterCloudSyncCompletion() async {
        guard let core = session?.core else { return }
        cloudSyncStatus = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.cloudSyncStatus()
        }
        guard session != nil else { return }
        _ = await hydrateSidebarUiPreferences(core: core)
        guard session != nil else { return }
        await refreshFleetAndActiveStage()
        guard session != nil else { return }
        await refreshPersonalAgentBriefing(openIfDiscovered: false)
    }

    /// Updates default permission mode (`default_session_mode`) across local draft state,
    /// dual-path synced `client_ui_prefs_v2` (which also updates daemon `set_account_default_mode`),
    /// and live `"__draft__"` peer draft config when composing a new session.
    public func persistDefaultSessionMode(_ mode: FfiSessionMode) {
        let normalized = OrbitMacComposerLogic.normalizePermissionMode(mode)
        draftMode = normalized
        let wireKey = Self.wireSessionModeKey(normalized)
        lastHydratedUiDefaultSessionMode = wireKey
        if normalized != .plan {
            enqueueUiPreferencesJsonPatch(["default_session_mode": wireKey])
        }
        if isDraftNewSession || activeScope == nil,
           let hostId = activeComposerHostId, !hostId.isEmpty {
            let draftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: nil)
            let draftText = composer.cachedDraftText(forKey: draftKey)
            publishLiveComposerDraft(forDraftKey: draftKey, text: draftText, immediate: true)
        }
    }

    public func persistNotificationPreferences(_ next: OrbitNotificationDeliveryPreferences) {
        notifications.preferences = next
        enqueueUiPreferencesJsonPatch([
            "notify_on_approval": next.notifyApproval,
            "notify_on_turn_complete": next.notifyTurnComplete,
            "notify_on_agent_error": next.notifyAgentError,
            "notify_on_goal_finished": next.notifyGoalFinished,
            "notify_sound_enabled": next.soundEnabled,
            "notify_quiet_hours_enabled": next.quietHours.enabled,
            "notify_quiet_start_hour": next.quietHours.startHour,
            "notify_quiet_end_hour": next.quietHours.endHour,
        ])
    }

    public func persistLocalePreference(_ languageCode: String) {
        let normalized = OrbitLocalizationState.normalizeLanguageCode(languageCode)
        OrbitLocalizationState.shared.setLanguage(normalized)
        let wireValue = normalized == "zh-Hans" ? "zh-CN" : normalized
        enqueueUiPreferencesJsonPatch(["locale": wireValue])
    }

    public func persistThemeMode(_ mode: OrbitAppearanceMode) {
        windowPreferences?.appearanceMode = mode
        enqueueUiPreferencesJsonPatch(["theme_mode": mode.rawValue])
    }

    public func persistEnterToSend(_ enabled: Bool) {
        windowPreferences?.sendOnEnter = enabled
        enqueueUiPreferencesJsonPatch(["enter_to_send": enabled])
    }

    public func persistStepDisplayMode(_ mode: OrbitMacWindowPreferences.StepDisplayMode) {
        windowPreferences?.stepDisplayMode = mode
        enqueueUiPreferencesJsonPatch([
            "step_display_mode": mode.rawValue,
            "coalesce_exploration": mode != .alwaysExpanded,
        ])
    }

    public func persistWorktreeDefaults(useWorktree: Bool, branchPrefix: String) {
        windowPreferences?.defaultUseWorktree = useWorktree
        windowPreferences?.worktreeBranchPrefix = branchPrefix
        enqueueUiPreferencesJsonPatch([
            "default_use_worktree": useWorktree,
            "worktree_branch_prefix": branchPrefix,
        ])
    }

    public func persistCustomKeybindings() {
        enqueueUiPreferencesJsonPatch(["custom_keybindings": shortcuts.customBindings])
    }

    public func persistDismissedGoalId(_ goalId: String) {
        guard !goalId.isEmpty else { return }
        sidebarPrefs.dismissedGoalIds.insert(goalId)
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(dismissedGoalIdsAdd: [goalId]),
            refreshSidebarAfter: false
        )
    }

    public func recordPersonalAgentVisit(hostId: String) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let clamped = UInt64(max(0, nowMs))
        sidebarPrefs.paLastVisitMsByHost[hostId] = clamped
        sidebarPrefs.paLastVisitMs = max(sidebarPrefs.paLastVisitMs, clamped)
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(paLastVisitMs: [hostId: nowMs]),
            refreshSidebarAfter: false
        )
    }

    // MARK: - App Lifecycle & Connectivity Hooks (SHL-03)

    public func handleAppForeground() {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.onAppForeground()
            }
            guard let self, self.session != nil else { return }
            _ = await self.hydrateSidebarUiPreferences(core: core)
            guard self.session != nil else { return }
            await self.refreshAllOnlineHostsAndActiveStage()
        }
    }

    public func handleAppBackground() {
        guard let core = session?.core else { return }
        Task { @MainActor in
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.onAppBackground()
            }
        }
    }

    public func handleNetworkChanged(isOffline: Bool) {
        if ui.isNetworkOffline != isOffline {
            ui.isNetworkOffline = isOffline
        }
        guard !isOffline, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.onNetworkChanged()
            }
            guard let self, self.session != nil else { return }
            await self.refreshAllOnlineHostsAndActiveStage()
        }
    }

    public func refreshAllOnlineHostsAndActiveStage() async {
        guard let core = session?.core else { return }
        await fleet.refreshOverview(core: core)
        await fleet.refreshAllOnlineHostDetails(core: core)
        await fleet.refreshSidebar(core: core)
        if let scope = activeScope, let stage = stagePool.existingStore(for: scope) {
            await stage.refreshDelta(core: core)
        }
        await refreshPersonalAgentBriefing(openIfDiscovered: false)
        syncDerivedActiveState()
    }

    public func refreshPendingPermissionsForAllOnlineHosts() async {
        guard let core = session?.core else { return }
        let onlineHostIds = fleet.hosts
            .filter { $0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay }
            .map(\.hostId)
        guard !onlineHostIds.isEmpty else { return }
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            for hostId in onlineHostIds {
                core.refreshPendingPermissions(hostId: hostId)
            }
        }
    }

    public func restartLocalDaemon() async {
        guard let desktop = session?.desktop else {
            showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        showToast(OrbitL10n.tr("Restarting local daemon…"), style: .info)
        do {
            let result: FfiLocalDaemonSyncResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.syncLocalDaemon(force: true)
            }
            localDaemonSyncResult = result
            if let core = session?.core {
                await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.connectAllHosts()
                }
            }
            await refreshAllOnlineHostsAndActiveStage()
            showToast(OrbitL10n.tr("Local daemon restarted"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: - Notification Safety Helpers & Non-Approval Transition Scanner (NTF-02 / NTF-04)

    static func extractToolName(from detail: FfiToolCallDetail) -> String? {
        switch detail {
        case .shell: return "bash"
        case .fileRead: return "read"
        case .fileEdit: return "edit"
        case .search: return "search"
        case .subagent: return "subagent"
        case let .generic(toolName, _): return toolName
        }
    }

    public static func extractToolArgumentsJson(from detail: FfiToolCallDetail) -> String? {
        switch detail {
        case let .generic(_, argumentsJson):
            return argumentsJson
        default:
            return nil
        }
    }

    static func resolveEffectivePermissionRisk(
        guardianAssessment: FfiGuardianAssessment?,
        title: String,
        commandOrPath: String,
        toolName: String?
    ) -> OrbitPermissionRiskLevel {
        let heuristic = OrbitBatchApprovalLogic.assessRisk(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName
        )
        guard let guardian = guardianAssessment else { return heuristic }
        let mapped: OrbitPermissionRiskLevel = {
            switch guardian.riskLevel {
            case .low: return .low
            case .medium: return .medium
            case .high: return .high
            case .critical: return .critical
            }
        }()
        let rank: (OrbitPermissionRiskLevel) -> Int = {
            switch $0 {
            case .low: return 0
            case .medium: return 1
            case .high: return 2
            case .critical: return 3
            }
        }
        return rank(mapped) >= rank(heuristic) ? mapped : heuristic
    }

    static func resolveWireAllowDecision(from allowedDecisions: [String]) -> String? {
        for raw in allowedDecisions {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm == "allow" || norm == "allow_once" || norm == "accept" || norm == "approve" {
                return raw
            }
        }
        return nil
    }

    static func resolveWireDenyDecision(from allowedDecisions: [String]) -> String? {
        for raw in allowedDecisions {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm == "deny" || norm == "reject" || norm == "cancel" || norm == "decline" {
                return raw
            }
        }
        return nil
    }

    /// Detects foreground-turn completion, agent error transitions, and autonomous Goal terminal
    /// transitions across all online hosts, firing `onNotificationEvent` with trigger-typed payloads.
    func scanNonApprovalNotificationTransitions() {
        guard onNotificationEvent != nil else { return }
        for (hostId, detail) in fleet.hostDetailsById {
            for agent in detail.agents where OrbitMacSidebarPresentation.isVisibleSidebarCard(agent) {
                let scopeKey = "\(hostId)::\(agent.agentId)"
                let prevRunning = notifications.lastForegroundRunningByScope[scopeKey]
                notifications.lastForegroundRunningByScope[scopeKey] = agent.isForegroundRunning

                let isErrorNow = agent.statusLabel.lowercased().contains("error")
                    || agent.statusLabel.lowercased().contains("failed")
                    || agent.activityState == .error
                let prevError = notifications.lastErrorByScope[scopeKey]
                notifications.lastErrorByScope[scopeKey] = isErrorNow

                if prevError == false && isErrorNow {
                    onNotificationEvent?(
                        OrbitMacNotificationPayload(
                            trigger: .agentError,
                            hostId: hostId,
                            agentId: agent.agentId,
                            title: agent.title.isEmpty ? OrbitL10n.tr("Session Error") : agent.title,
                            body: agent.attentionLabel ?? OrbitL10n.tr("Agent encountered an error"),
                            tag: "error:\(scopeKey):\(agent.latestSeq)"
                        )
                    )
                } else if prevRunning == true && !agent.isForegroundRunning && !agent.isAwaitingPermission && !isErrorNow {
                    onNotificationEvent?(
                        OrbitMacNotificationPayload(
                            trigger: .turnComplete,
                            hostId: hostId,
                            agentId: agent.agentId,
                            title: agent.title.isEmpty ? OrbitL10n.tr("Turn Completed") : agent.title,
                            body: OrbitL10n.tr("Finished responding"),
                            tag: "turn:\(scopeKey):\(agent.latestSeq)"
                        )
                    )
                }
            }

            for goal in detail.goalRuns {
                let goalKey = "\(hostId)::\(goal.goalId)"
                let statusToken: String = {
                    switch goal.status {
                    case .running: return "running"
                    case .verifying: return "verifying"
                    case .paused: return "paused"
                    case .succeeded: return "succeeded"
                    case .failed: return "failed"
                    case .canceled: return "canceled"
                    }
                }()
                let prev = notifications.lastGoalStatusById[goalKey]
                notifications.lastGoalStatusById[goalKey] = statusToken
                let wasActive = (prev == "running" || prev == "verifying")
                let isTerminal = (goal.status == .succeeded || goal.status == .failed)
                if wasActive && isTerminal {
                    let body = goal.status == .succeeded
                        ? OrbitL10n.tr("Autonomous goal succeeded")
                        : OrbitL10n.tr("Autonomous goal failed")
                    onNotificationEvent?(
                        OrbitMacNotificationPayload(
                            trigger: .goalFinished,
                            hostId: hostId,
                            agentId: goal.agentId,
                            title: goal.objective.isEmpty ? OrbitL10n.tr("Goal Finished") : goal.objective,
                            body: body,
                            tag: "goal:\(goalKey):\(statusToken)"
                        )
                    )
                }
            }
        }
    }

    // MARK: - Archive Undo & Chrome-Style Next-Sibling Navigation

    func recordPendingArchiveUndo(_ record: OrbitMacPendingArchiveUndoRecord) {
        ui.lastArchivedUndo = record
        ui.undoArchiveClearTask?.cancel()
        ui.undoArchiveClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            if self?.ui.lastArchivedUndo?.agentId == record.agentId
                && self?.ui.lastArchivedUndo?.archivedAtMs == record.archivedAtMs {
                self?.ui.lastArchivedUndo = nil
            }
        }
    }

    @discardableResult
    public func undoLastArchive() -> Bool {
        guard let record = ui.lastArchivedUndo, let core = session?.core else { return false }
        ui.lastArchivedUndo = nil
        ui.undoArchiveClearTask?.cancel()
        ui.undoArchiveClearTask = nil
        dismissToast()

        Task { @MainActor [weak self] in
            let draftJson: String? = {
                guard !record.savedDraftText.isEmpty, !record.draftKey.isEmpty else { return nil }
                let draftRecord = OrbitComposerDraftRecord(
                    text: record.savedDraftText,
                    updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                )
                guard let data = try? JSONEncoder().encode(draftRecord) else { return nil }
                return String(data: data, encoding: .utf8)
            }()
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.unarchiveAgent(hostId: record.hostId, agentId: record.agentId)
                if let draftJson {
                    try? core.setComposerDraft(draftKey: record.draftKey, draftJson: draftJson)
                }
            }
            guard let self, self.session != nil else { return }
            if !record.savedAttachments.isEmpty {
                self.attachmentsByDraftKey[record.draftKey] = record.savedAttachments
            }
            if !record.savedRichAttachments.isEmpty, !record.draftKey.isEmpty {
                self.composerParity.richAttachmentsByDraftKey[record.draftKey] = record.savedRichAttachments
            }
            if !record.savedDraftText.isEmpty,
               !record.draftKey.isEmpty,
               self.composer.cachedDraftText(forKey: record.draftKey).isEmpty {
                self.composer.applyRemoteDraft(
                    forKey: record.draftKey,
                    text: record.savedDraftText,
                    isFromRemote: false,
                    core: nil
                )
            }
            if (!record.savedAttachments.isEmpty || !record.savedRichAttachments.isEmpty),
               !record.draftKey.isEmpty {
                self.syncRichAttachmentsToDraftStore(forDraftKey: record.draftKey)
            }
            await self.fleet.refreshHostDetail(hostId: record.hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.syncDerivedActiveState()
            self.selectSession(hostId: record.hostId, agentId: record.agentId)
            self.showToast(OrbitL10n.fmt("Restored %@", record.title), style: .success)
        }
        return true
    }

    public func performToastAction(_ kind: OrbitMacToast.ActionKind) {
        switch kind {
        case .undoArchive:
            _ = undoLastArchive()
        case let .openExternalURL(raw):
            if let url = Self.isAllowedDirectRemoteMediaURL(raw) {
                NSWorkspace.shared.open(url)
            }
        case let .openSettings(section):
            requestedSettingsSection = section
            onOpenSettingsRequested?(section)
        case let .revealInFinder(path):
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
        case .retryLastAction:
            Task { @MainActor [weak self] in
                await self?.refreshAllOnlineHostsAndActiveStage()
            }
        }
        dismissToast()
    }

    func conversationTitle(hostId: String, agentId: String) -> String {
        if let agent = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId }),
           !agent.title.isEmpty {
            return agent.title
        }
        if let sidebar = fleet.sidebar {
            for item in sidebar.needsAttention + sidebar.pinnedConversations where item.hostId == hostId && item.agent.agentId == agentId {
                return item.agent.title
            }
            for project in sidebar.projects where project.hostId == hostId {
                for item in project.conversations + project.unclassifiedConversations where item.agent.agentId == agentId {
                    return item.agent.title
                }
                for ws in project.workspaces {
                    if let item = ws.conversations.first(where: { $0.agent.agentId == agentId }) {
                        return item.agent.title
                    }
                }
            }
        }
        return agentId
    }

    /// Chrome-style next-sibling selection when removing/archiving an active session.
    func nextSiblingSessionAfterRemoving(hostId: String, agentId: String) -> OrbitSessionScopeKey? {
        let ordered = flattenedVisibleSidebarSessions()
        guard let idx = ordered.firstIndex(where: { $0.hostId == hostId && $0.agentId == agentId }) else {
            return ordered.first(where: { !($0.hostId == hostId && $0.agentId == agentId) })
        }
        if idx + 1 < ordered.count {
            return ordered[idx + 1]
        }
        if idx > 0 {
            return ordered[idx - 1]
        }
        return nil
    }

    /// Returns visible top-level sidebar conversations in display order (for `⌘1–⌘9` and next-sibling).
    public func flattenedVisibleSidebarSessions() -> [OrbitSessionScopeKey] {
        guard let sidebar = fleet.sidebar else { return [] }
        let hiddenKeys = sidebarPrefs.hiddenProjectKeys
        let manualOrder = sidebarPrefs.threadManualOrder
        let isManualSort = fleet.sort == .manual

        var seenThreadKeys: Set<String> = []
        var result: [OrbitSessionScopeKey] = []

        func appendVisible(_ item: FfiSidebarConversation) {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(item.agent) else { return }
            let threadKey = OrbitMacSidebarPresentation.threadKey(hostId: item.hostId, agentId: item.agent.agentId)
            guard seenThreadKeys.insert(threadKey).inserted else { return }
            result.append(OrbitSessionScopeKey(hostId: item.hostId, agentId: item.agent.agentId))
        }

        for item in sidebar.needsAttention {
            appendVisible(item)
        }
        for item in sidebar.pinnedConversations {
            appendVisible(item)
        }
        let promotedKeys = seenThreadKeys

        var seenProjectIds: Set<String> = []
        for project in sidebar.projects {
            guard seenProjectIds.insert(project.id).inserted else { continue }
            let projectScopeKey = project.scopeKey.isEmpty ? project.id : project.scopeKey
            let allVisible = OrbitMacSidebarPresentation.allVisibleConversations(for: project)
            if OrbitMacSidebarPresentation.isProjectHiddenByOverlay(
                project: project,
                allVisibleConversations: allVisible,
                hiddenProjectKeys: hiddenKeys,
                selectedHostId: fleet.selectedHostId,
                activeCwd: activeCwd
            ) {
                continue
            }

            var seenWorkspaceIds: Set<String> = []
            var curatedMembersByWorkspace: [(workspace: FfiSidebarWorkspaceGroup, members: [FfiSidebarConversation])] = []
            for ws in project.workspaces where ws.isCurated {
                guard seenWorkspaceIds.insert(ws.workspaceId).inserted else { continue }
                let members = ws.conversations.filter { conv in
                    guard OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent) else { return false }
                    let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                    return seenThreadKeys.insert(key).inserted
                }
                curatedMembersByWorkspace.append((ws, members))
            }

            let unclassifiedRaw = OrbitMacSidebarPresentation.visibleUnclassifiedConversations(
                for: project,
                promotedKeys: promotedKeys
            ).filter { conv in
                let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                return seenThreadKeys.insert(key).inserted
            }

            guard !isProjectCollapsed(project) else { continue }

            for entry in curatedMembersByWorkspace where isWorkspaceExpandedInSidebar(entry.workspace) {
                let ws = entry.workspace
                let wsScope = ws.scopeKey.isEmpty
                    ? OrbitMacSidebarPresentation.workspaceKey(hostId: project.hostId, workspaceId: ws.workspaceId)
                    : ws.scopeKey
                let orderedMembers = isManualSort
                    ? OrbitMacSidebarPresentation.applyManualOrder(
                        entry.members,
                        orderedIds: manualOrder[wsScope],
                        idOf: { $0.agent.agentId }
                    )
                    : entry.members
                for item in orderedMembers {
                    result.append(OrbitSessionScopeKey(hostId: item.hostId, agentId: item.agent.agentId))
                }
            }

            let orderedUnclassified = isManualSort
                ? OrbitMacSidebarPresentation.applyManualOrder(
                    unclassifiedRaw,
                    orderedIds: manualOrder[projectScopeKey],
                    idOf: { $0.agent.agentId }
                )
                : unclassifiedRaw
            let maxVisible = OrbitMacSidebarPresentation.maxVisibleConversationsPerProject
            let selectedUnclassifiedIdx = orderedUnclassified.firstIndex { item in
                workspacePanel == .conversation
                    && !isDraftNewSession
                    && fleet.selectedHostId == item.hostId
                    && fleet.selectedAgentId == item.agent.agentId
            } ?? -1
            let isExpandedAll = expandedMoreProjectIds.contains(project.id)
                || fleet.filter == .activeUnread
                || selectedUnclassifiedIdx >= maxVisible
            let visibleCount = isExpandedAll
                ? orderedUnclassified.count
                : min(orderedUnclassified.count, maxVisible)
            for idx in 0..<visibleCount {
                let item = orderedUnclassified[idx]
                result.append(OrbitSessionScopeKey(hostId: item.hostId, agentId: item.agent.agentId))
            }
        }
        return result
    }

    public func isWorkspaceExpandedInSidebar(_ workspace: FfiSidebarWorkspaceGroup) -> Bool {
        if fleet.filter == .activeUnread {
            return true
        }
        if workspace.isCurated {
            return sidebarPrefs.expandedWorkspaceIds.contains(workspace.workspaceId)
        }
        return !collapsedWorkspaceIds.contains(workspace.workspaceId)
    }

    public func toggleCuratedOrLegacyWorkspaceExpanded(_ workspace: FfiSidebarWorkspaceGroup) {
        if workspace.isCurated {
            if sidebarPrefs.expandedWorkspaceIds.contains(workspace.workspaceId) {
                sidebarPrefs.expandedWorkspaceIds.remove(workspace.workspaceId)
            } else {
                sidebarPrefs.expandedWorkspaceIds.insert(workspace.workspaceId)
            }
        } else {
            toggleWorkspaceCollapsed(workspace.workspaceId)
        }
    }

    /// Selects the `1`-based visible sidebar conversation (`⌘1`–`⌘9`).
    @discardableResult
    public func selectVisibleSidebarThread(at oneBasedIndex: Int) -> Bool {
        let idx = oneBasedIndex - 1
        let items = flattenedVisibleSidebarSessions()
        guard idx >= 0 && idx < items.count else { return false }
        let target = items[idx]
        selectSession(hostId: target.hostId, agentId: target.agentId)
        return true
    }

    /// Jumps to the next session awaiting approval or needing attention (`⌘⇧A`).
    @discardableResult
    public func jumpToNextAttentionItem() -> Bool {
        guard let sidebar = fleet.sidebar, !sidebar.needsAttention.isEmpty else {
            showToast(OrbitL10n.tr("No pending approvals right now"), style: .info)
            return false
        }
        let items = sidebar.needsAttention.filter { OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent) }
        guard !items.isEmpty else { return false }
        if let active = activeScope,
           let curIdx = items.firstIndex(where: { $0.hostId == active.hostId && $0.agent.agentId == active.agentId }) {
            let next = items[(curIdx + 1) % items.count]
            selectSession(hostId: next.hostId, agentId: next.agent.agentId)
            return true
        }
        let first = items[0]
        selectSession(hostId: first.hostId, agentId: first.agent.agentId)
        return true
    }

    /// Steps previous/next within the active session's workspace peers (`⌘⌥←` / `⌘⌥→` or `⌃⇧Tab` / `⌃Tab`).
    @discardableResult
    public func stepWorkspaceSession(delta: Int) -> Bool {
        guard let scope = activeScope else { return false }
        let peers = activeWorkspacePeerConversations()
        guard peers.count >= 2,
              let currentIdx = peers.firstIndex(where: { $0.agent.agentId == scope.agentId }) else {
            return false
        }
        let nextIdx = ((currentIdx + delta) % peers.count + peers.count) % peers.count
        let target = peers[nextIdx]
        selectSession(hostId: target.hostId, agentId: target.agent.agentId)
        return true
    }

    public func activeWorkspacePeerConversations() -> [FfiSidebarConversation] {
        guard let scope = activeScope,
              let wsId = activeAgent?.workspaceId,
              !wsId.isEmpty,
              let sidebar = fleet.sidebar else {
            return []
        }
        for project in sidebar.projects where project.hostId == scope.hostId {
            if let ws = project.workspaces.first(where: { $0.workspaceId == wsId }) {
                return ws.conversations.filter { OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent) }
            }
        }
        return []
    }

    /// Selects a session and optionally triggers Stage auto-pagination to a target timeline `seq`.
    public func selectSession(hostId: String, agentId: String, jumpToSeq: UInt64?) {
        selectSession(hostId: hostId, agentId: agentId)
        if let jumpToSeq, jumpToSeq > 0 {
            ui.requestJump(hostId: hostId, agentId: agentId, seq: jumpToSeq)
        }
    }

    /// Selects the primary conversation inside a Curated Workspace (priority: last-visited > attention > running > latest).
    public func selectCuratedWorkspacePrimarySession(hostId: String, workspace: FfiSidebarWorkspaceGroup) {
        let candidates = workspace.conversations.filter { OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent) }
        guard !candidates.isEmpty else {
            startNewSessionDraft(hostId: hostId, cwd: workspace.cwd)
            return
        }
        let wsKey = "\(hostId)::\(workspace.workspaceId)"
        if let rememberedId = ui.lastSelectedAgentByWorkspace[wsKey],
           let match = candidates.first(where: { $0.agent.agentId == rememberedId }) {
            selectSession(hostId: match.hostId, agentId: match.agent.agentId)
            return
        }
        if let attention = candidates.first(where: { $0.agent.isAwaitingPermission }) {
            selectSession(hostId: attention.hostId, agentId: attention.agent.agentId)
            return
        }
        if let running = candidates.first(where: { $0.agent.isForegroundRunning || $0.agent.isRunning }) {
            selectSession(hostId: running.hostId, agentId: running.agent.agentId)
            return
        }
        selectSession(hostId: candidates[0].hostId, agentId: candidates[0].agent.agentId)
    }

    // MARK: - Complete Sidebar, Conversation, Project & Workspace Mutations

    public func renameConversation(hostId: String, agentId: String, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.updateAgentIdentity(
                    hostId: hostId,
                    agentId: agentId,
                    handle: nil,
                    title: trimmed,
                    taskSummary: nil,
                    lockHandle: false,
                    lockTitle: true
                )
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.syncDerivedActiveState()
        }
    }

    public func unarchiveConversation(hostId: String, agentId: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.unarchiveAgent(hostId: hostId, agentId: agentId)
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.syncDerivedActiveState()
            self.selectSession(hostId: hostId, agentId: agentId)
            self.showToast(OrbitL10n.tr("Session restored"), style: .success)
        }
    }

    public func deleteConversationPermanently(hostId: String, agentId: String) {
        guard let core = session?.core else { return }
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let wasSelected = activeScope == targetScope
        let nextSibling = wasSelected ? nextSiblingSessionAfterRemoving(hostId: hostId, agentId: agentId) : nil
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.deleteAgent(hostId: hostId, agentId: agentId)
            }
            guard let self, self.session != nil else { return }
            self.stagePool.evict(targetScope)
            self.cleanupInspectorResources(for: targetScope)
            let draftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
            self.attachmentsByDraftKey.removeValue(forKey: draftKey)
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
            self.showToast(OrbitL10n.tr("Conversation deleted permanently"), style: .info)
        }
    }

    public func detachConversation(hostId: String, agentId: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.detachAgent(hostId: hostId, agentId: agentId)
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.showToast(OrbitL10n.tr("Detached conversation from runtime"), style: .info)
        }
    }

    public func reclaimConversation(
        hostId: String,
        agentId: String,
        summaryNote: String? = nil,
        appendToWorkspaceBoard: Bool = true
    ) {
        guard let desktop = session?.desktop, let core = session?.core else { return }
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let wasSelected = activeScope == targetScope
        let nextSibling = wasSelected ? nextSiblingSessionAfterRemoving(hostId: hostId, agentId: agentId) : nil
        let title = conversationTitle(hostId: hostId, agentId: agentId)
        let draftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
        let savedDraftText = composer.cachedDraftText(forKey: draftKey)
        let savedAttachments = attachmentsByDraftKey[draftKey] ?? []
        let savedRichAttachments = composerParity.richAttachmentsByDraftKey[draftKey] ?? []
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.harvestConversation(
                        hostId: hostId,
                        agentId: agentId,
                        summaryNote: summaryNote,
                        appendToWorkspaceBoard: appendToWorkspaceBoard
                    )
                }
                guard let self, self.session != nil else { return }
                self.recordPendingArchiveUndo(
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
                self.stagePool.evict(targetScope)
                self.cleanupInspectorResources(for: targetScope)
                self.attachmentsByDraftKey.removeValue(forKey: draftKey)
                self.composerParity.richAttachmentsByDraftKey.removeValue(forKey: draftKey)
                self.composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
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
                    OrbitL10n.tr("Reclaimed conversation into workspace history"),
                    style: .success,
                    actionLabel: OrbitL10n.tr("Undo"),
                    actionKind: .undoArchive,
                    durationSeconds: 8.0
                )
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func summarizeConversation(hostId: String, agentId: String) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.summarizeAgent(hostId: hostId, agentId: agentId)
            }
            self?.showToast(OrbitL10n.tr("Generating conversation summary…"), style: .info)
        }
    }

    public func moveConversationToWorkspace(
        hostId: String,
        agentId: String,
        targetWorkspaceId: String?,
        newWorkspaceTitle: String? = nil,
        makeUnclassified: Bool = false
    ) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.moveAgentToWorkspaceV2(
                    hostId: hostId,
                    agentId: agentId,
                    targetWorkspaceId: targetWorkspaceId,
                    newWorkspaceTitle: newWorkspaceTitle,
                    makeUnclassified: makeUnclassified
                )
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.showToast(
                makeUnclassified
                    ? OrbitL10n.tr("Removed from workspace group")
                    : OrbitL10n.tr("Moved conversation to workspace"),
                style: .success
            )
        }
    }

    public func createMissionWorkspace(
        hostId: String,
        sourceCwd: String,
        title: String,
        isolation: FfiWorkspaceIsolation = .local,
        worktreeMode: FfiWorktreeCreateMode = .branchOff,
        worktreeBranch: String? = nil,
        baseRef: String? = nil,
        prNumber: UInt32? = nil,
        moveAgentId: String? = nil
    ) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            do {
                if let moveAgentId, !moveAgentId.isEmpty, isolation == .local {
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.moveAgentToWorkspaceV2(
                            hostId: hostId,
                            agentId: moveAgentId,
                            targetWorkspaceId: nil,
                            newWorkspaceTitle: trimmed,
                            makeUnclassified: false
                        )
                    }
                } else {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try core.createWorkspaceV2(
                            req: FfiCreateWorkspaceV2Request(
                                hostId: hostId,
                                sourceCwd: sourceCwd,
                                title: trimmed,
                                isolation: isolation,
                                worktreeMode: worktreeMode,
                                worktreeBranch: worktreeBranch,
                                baseRef: baseRef,
                                prNumber: prNumber
                            )
                        )
                    }
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                await self.fleet.refreshSidebar(core: core)
                self.showToast(OrbitL10n.fmt("Created workspace \"%@\"", trimmed), style: .success)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func renameWorkspace(hostId: String, workspaceId: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.renameWorkspaceConfirmed(hostId: hostId, workspaceId: workspaceId, title: trimmed)
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                await self.fleet.refreshSidebar(core: core)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func mergeWorkspaces(hostId: String, sourceWorkspaceId: String, targetWorkspaceId: String) {
        guard sourceWorkspaceId != targetWorkspaceId, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.mergeWorkspaces(
                    hostId: hostId,
                    sourceWorkspaceId: sourceWorkspaceId,
                    targetWorkspaceId: targetWorkspaceId
                )
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.showToast(OrbitL10n.tr("Merged workspaces"), style: .success)
        }
    }

    public func archiveWorkspace(hostId: String, workspaceId: String, keepAgentsUnclassified: Bool) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.archiveWorkspaceV2(
                        hostId: hostId,
                        workspaceId: workspaceId,
                        keepAgentsUnclassified: keepAgentsUnclassified
                    )
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                await self.fleet.refreshSidebar(core: core)
                self.showToast(
                    keepAgentsUnclassified
                        ? OrbitL10n.tr("Ungrouped workspace conversations")
                        : OrbitL10n.tr("Archived workspace"),
                    style: .info
                )
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func organizeProjectWorkspaces(hostId: String, projectRoot: String, agentIds: [String], autoApply: Bool = true) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.organizeProjectWorkspaces(
                    hostId: hostId,
                    projectRoot: projectRoot,
                    agentIds: agentIds,
                    autoApply: autoApply
                )
            }
            self?.showToast(OrbitL10n.tr("AI organizing project workspaces…"), style: .info)
        }
    }

    public func renameProject(_ project: FfiSidebarProjectGroup, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core else { return }
        let dirs = project.directories.isEmpty ? [project.primaryCwd] : project.directories
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.upsertProject(
                        projectId: project.pinnedProjectId,
                        hostId: project.hostId,
                        name: trimmed,
                        directories: dirs
                    )
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshSidebar(core: core)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func hideOrDeleteProject(_ project: FfiSidebarProjectGroup, archiveConversations: Bool) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            do {
                if archiveConversations {
                    let allIds = Set(
                        (project.conversations + project.unclassifiedConversations + project.workspaces.flatMap(\.conversations))
                            .filter { $0.agent.archivedAtRfc3339 == nil }
                            .map(\.agent.agentId)
                    )
                    if !allIds.isEmpty {
                        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                            for aid in allIds {
                                core.archiveAgent(hostId: project.hostId, agentId: aid)
                            }
                        }
                    }
                }
                if let pinnedId = project.pinnedProjectId, !pinnedId.isEmpty {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try core.removeProject(projectId: pinnedId)
                    }
                }
                guard let self, self.session != nil else { return }
                let hiddenKey = OrbitMacSidebarPresentation.projectHiddenLookupKey(
                    hostId: project.hostId,
                    primaryCwd: project.primaryCwd
                )
                self.sidebarPrefs.hiddenProjectKeys.insert(hiddenKey)
                self.enqueueUiPreferencesWrite(
                    patch: FfiClientUiPreferencesPatch(hiddenProjectKeys: [hiddenKey: true]),
                    refreshSidebarAfter: true
                )
                await self.fleet.refreshSidebar(core: core)
                self.showToast(OrbitL10n.fmt("Removed project %@", project.name), style: .info)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func reorderPinnedConversations(_ orderedKeys: [String]) {
        guard !orderedKeys.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.reorderPinnedAgents(orderedKeys: orderedKeys)
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshSidebar(core: core)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func reorderProjects(_ orderedKeys: [String]) {
        guard !orderedKeys.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.reorderProjects(orderedKeys: orderedKeys)
                }
                guard let self, self.session != nil else { return }
                if self.fleet.sort != .manual {
                    self.setSidebarSort(.manual)
                }
                await self.fleet.refreshSidebar(core: core)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func reorderScopeThreads(scopeKey: String, orderedAgentIds: [String]) {
        guard !scopeKey.isEmpty, !orderedAgentIds.isEmpty else { return }
        sidebarPrefs.threadManualOrder[scopeKey] = orderedAgentIds
        if fleet.sort != .manual {
            setSidebarSort(.manual)
        }
        enqueueUiPreferencesWrite(
            patch: FfiClientUiPreferencesPatch(threadManualOrder: [scopeKey: orderedAgentIds]),
            refreshSidebarAfter: true
        )
    }

    public func spawnWorkspacePeer(
        hostId: String,
        workspaceId: String,
        cwd: String,
        provider: FfiProviderKind? = nil,
        initialPrompt: String = ""
    ) {
        guard let core = session?.core else { return }
        let resolvedProvider = provider ?? effectiveComposerProvider
        let resolvedModel = draftModelsByProvider[resolvedProvider]
        let resolvedEffort = draftEffortsByProvider[resolvedProvider]
        let resolvedFast = draftFastModeByProvider[resolvedProvider]
        let resolvedMode = effectiveComposerMode
        let resolvedAcpAgentId = resolvedProvider == .acp ? draftAcpAgentId : nil
        Task { @MainActor [weak self] in
            let createdId: String = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.spawnWorkspacePeer(
                    req: FfiSpawnWorkspacePeerRequest(
                        hostId: hostId,
                        workspaceId: workspaceId,
                        cwd: cwd,
                        extraDirs: [],
                        provider: resolvedProvider,
                        acpAgentId: resolvedAcpAgentId,
                        model: resolvedModel,
                        effort: resolvedEffort,
                        fastMode: resolvedFast,
                        mode: resolvedMode,
                        initialPrompt: initialPrompt,
                        worktreeBranch: nil,
                        handle: nil,
                        profileId: nil
                    )
                )
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            if !createdId.isEmpty {
                self.selectSession(hostId: hostId, agentId: createdId)
            }
        }
    }

    public func resolveWorkspaceConflict(hostId: String, workspaceId: String, filePath: String? = nil, resolution: String? = nil) {
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.resolveWorkspaceConflict(
                    hostId: hostId,
                    workspaceId: workspaceId,
                    filePath: filePath,
                    resolution: resolution
                )
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.showToast(OrbitL10n.tr("Marked workspace conflict resolved"), style: .success)
        }
    }

    // MARK: - Combined Local + Remote FTS5 Message Search (CMD-03 / STG-FIND)

    public func searchMessagesCombined(
        query: String,
        hostId: String? = nil,
        agentId: String? = nil,
        limit: UInt32 = 30
    ) async -> [FfiConversationSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core else { return [] }
        let rawLocalHits: [FfiConversationSearchHit] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.searchMessages(query: trimmed, limit: limit)
        }
        let localHits: [FfiConversationSearchHit] = rawLocalHits.filter { hit in
            if let hostId, !hostId.isEmpty, hit.hostId != hostId {
                return false
            }
            if let agentId, !agentId.isEmpty, hit.agentId != agentId {
                return false
            }
            return true
        }
        var merged = localHits
        var seen = Set(localHits.map { "\($0.hostId)::\($0.agentId)::\($0.seq)" })

        // Query explicit host when scoped, or fan out across ALL online non-local hosts when unscoped.
        let remoteTargetHostIds: [String] = {
            if let hostId, !hostId.isEmpty {
                return [hostId]
            }
            return fleet.hosts
                .filter { ($0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay) && !$0.isLocal }
                .map(\.hostId)
        }()

        if !remoteTargetHostIds.isEmpty {
            let remoteHitBatches: [[ConversationSearchHit]] = await withTaskGroup(
                of: [ConversationSearchHit].self
            ) { group in
                for targetHost in remoteTargetHostIds {
                    group.addTask {
                        guard !Task.isCancelled else { return [] }
                        do {
                            let resp: SearchMessagesResponse = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                                try core.searchMessagesRemote(
                                    req: SearchMessagesRequest(
                                        query: trimmed,
                                        hostId: targetHost,
                                        agentId: agentId,
                                        limit: limit
                                    )
                                )
                            }
                            return resp.hits
                        } catch {
                            if !(error is CancellationError) {
                                OrbitMacLogger.shared.log(
                                    category: "search",
                                    level: .warning,
                                    message: "Remote message search failed for host \(targetHost): \(error.localizedDescription)"
                                )
                            }
                            return []
                        }
                    }
                }
                var collected: [[ConversationSearchHit]] = []
                for await batch in group {
                    collected.append(batch)
                }
                return collected
            }

            for hits in remoteHitBatches {
                for hit in hits {
                    if let hostId, !hostId.isEmpty, hit.hostId != hostId {
                        continue
                    }
                    if let agentId, !agentId.isEmpty, hit.agentId != agentId {
                        continue
                    }
                    let dedup = "\(hit.hostId)::\(hit.agentId)::\(hit.seq)"
                    if seen.insert(dedup).inserted {
                        merged.append(
                            FfiConversationSearchHit(
                                hostId: hit.hostId,
                                hostName: hit.hostName,
                                agentId: hit.agentId,
                                seq: hit.seq,
                                role: hit.role,
                                title: hit.title,
                                projectName: hit.projectName,
                                snippet: hit.snippet,
                                updatedAtRfc3339: hit.updatedAtRfc3339
                            )
                        )
                    }
                }
            }
        }
        return merged
    }

    // MARK: - Modal & Sheet Launchers

    public func openWorktreeHandoffSheet(
        hostId: String,
        agentId: String,
        direction: FfiWorktreeHandoffDirection = .worktreeToLocal
    ) {
        let title = conversationTitle(hostId: hostId, agentId: agentId)
        let workspaceId = resolvedConversationWorkspaceId(hostId: hostId, agentId: agentId)
        ui.worktreeHandoffRequest = OrbitMacWorktreeHandoffRequest(
            hostId: hostId,
            agentId: agentId,
            workspaceId: workspaceId,
            direction: direction,
            title: title
        )
    }

    public func openExportTranscriptSheet(hostId: String? = nil, agentId: String? = nil) {
        guard let h = hostId ?? activeScope?.hostId,
              let a = agentId ?? activeScope?.agentId else {
            showToast(OrbitL10n.tr("Select a conversation to export"), style: .info)
            return
        }
        ui.exportTranscriptRequest = OrbitMacScopedSessionSheetRequest(
            hostId: h,
            agentId: a,
            title: conversationTitle(hostId: h, agentId: a),
            cwd: resolvedCwdForSession(hostId: h, agentId: a)
        )
    }

    /// Exports the conversation's Markdown transcript off-main and copies it to the system clipboard.
    public func copyConversationTranscript(hostId: String, agentId: String) {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .error)
            return
        }
        let options = FfiExportOptions(
            format: .markdown,
            includeThinking: false,
            includeToolCalls: true,
            includeTimestamps: true
        )
        Task { @MainActor in
            do {
                let exported: FfiExportedTranscript = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.exportAgentTranscript(
                        hostId: hostId,
                        agentId: agentId,
                        options: options
                    )
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(exported.content, forType: .string)
                showToast(OrbitL10n.tr("Copied transcript to clipboard"), style: .success)
            } catch {
                showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func openCopyCodeBlocksSheet(hostId: String? = nil, agentId: String? = nil) {
        guard let h = hostId ?? activeScope?.hostId,
              let a = agentId ?? activeScope?.agentId else {
            showToast(OrbitL10n.tr("Select a conversation first"), style: .info)
            return
        }
        ui.copyCodeBlocksRequest = OrbitMacScopedSessionSheetRequest(
            hostId: h,
            agentId: a,
            title: conversationTitle(hostId: h, agentId: a),
            cwd: resolvedCwdForSession(hostId: h, agentId: a)
        )
    }

    public func openPairingQrSheet(hostId: String? = nil) {
        let resolvedHost = hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        guard let resolvedHost else {
            showToast(OrbitL10n.tr("No connected host available"), style: .warning)
            return
        }
        ui.pairingQrHostId = resolvedHost
    }

    private func resolvedCwdForSession(hostId: String, agentId: String) -> String {
        if let agent = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId }),
           !agent.cwd.isEmpty {
            return agent.cwd
        }
        return activeCwd
    }
}
