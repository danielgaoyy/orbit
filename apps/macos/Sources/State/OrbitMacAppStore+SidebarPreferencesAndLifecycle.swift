import Foundation

// MARK: - Bidirectional UI Preferences Sync, Sidebar Collapse/Sort/Filter & App Lifecycle

extension OrbitMacAppStore {
    private struct DecodedExtraUiPrefs: Decodable {
        let custom_keybindings: [String: String]?
        let project_account_slots: [String: String]?
    }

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

        let syncedPrimaryHostId = fetched.primaryRouter?.hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPrimaryHostId = (syncedPrimaryHostId?.isEmpty == false) ? syncedPrimaryHostId : nil
        if sidebarPrefs.primaryRouterHostId != normalizedPrimaryHostId {
            sidebarPrefs.primaryRouterHostId = normalizedPrimaryHostId
        }

        let prefs = fetched.prefs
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

    func applyExtendedUiPreferences(_ prefs: FfiClientUiPreferences, rawJson: String) {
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

        let trimmedLocale = prefs.locale.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLocale.isEmpty {
            let normalized = OrbitLocalizationState.normalizeLanguageCode(trimmedLocale)
            if OrbitLocalizationState.shared.preferredLanguage != normalized {
                OrbitLocalizationState.shared.setLanguage(normalized)
            }
        }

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

        if let data = rawJson.data(using: .utf8),
           let extra = try? JSONDecoder().decode(DecodedExtraUiPrefs.self, from: data) {
            if let rawBindings = extra.custom_keybindings {
                shortcuts.applySyncedBindings(rawBindings)
            }
            if let rawProjectSlots = extra.project_account_slots,
               sidebarPrefs.projectAccountSlotsByKey != rawProjectSlots {
                sidebarPrefs.projectAccountSlotsByKey = rawProjectSlots
            }
        }
    }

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

    // MARK: - Sidebar Sort, Filter, Collapse & Project Directory Actions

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
        } else if expandedMoreProjectIds.contains(projectId) {
            expandedMoreProjectIds.remove(projectId)
        }
    }

    @discardableResult
    public func addProjectDirectory(hostId: String, directory: String, name: String? = nil) async -> Bool {
        guard !hostId.isEmpty,
              !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let core = session?.core else { return false }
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
        let scope = resolvedCanonicalScope(for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId))
        let knownSeq = max(
            resolvedFleetAgentCard(hostId: scope.hostId, agentId: scope.agentId)?.latestSeq ?? 0,
            stagePool.existingStore(for: scope)?.latestSeq ?? 0
        )
        if unread {
            manualUnreadSuppressedAutoReadScopes[scope] = knownSeq
            lastMarkedSeenSeqByScope.removeValue(forKey: scope)
        } else {
            manualUnreadSuppressedAutoReadScopes.removeValue(forKey: scope)
            if knownSeq > 0 {
                lastMarkedSeenSeqByScope[scope] = max(lastMarkedSeenSeqByScope[scope] ?? 0, knownSeq)
            }
        }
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

    // MARK: - App Lifecycle & Connectivity Hooks (`SHL-03`)

    /// Drives Rust `orbit-client-core` foreground/background transitions strictly from true window
    /// visibility (hidden, minimized, tray-only, or fully occluded on another Space), matching Tauri
    /// Desktop's `document.visibilityState` contract so unfocused-but-visible windows keep streaming.
    public func handleAppVisibilityChanged(isVisible: Bool) {
        if isVisible {
            if isAppCoreInBackground {
                handleAppForeground()
            }
        } else {
            handleAppBackground()
        }
    }

    public func handleAppForeground() {
        appLifecycleSequence &+= 1
        let seq = appLifecycleSequence
        isAppCoreInBackground = false
        backgroundSoftTrimTask?.cancel()
        backgroundSoftTrimTask = nil
        guard let core = session?.core else { return }
        let previousTask = appLifecycleTask
        appLifecycleTask = Task { @MainActor [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self, self.session != nil, self.appLifecycleSequence == seq else { return }
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.onAppForeground()
            }
            guard self.session != nil, self.appLifecycleSequence == seq else { return }
            _ = await self.hydrateSidebarUiPreferences(core: core)
            guard self.session != nil, self.appLifecycleSequence == seq else { return }
            await self.refreshAllOnlineHostsAndActiveStage()
        }
    }

    public func handleAppBackground() {
        appLifecycleSequence &+= 1
        let seq = appLifecycleSequence
        isAppCoreInBackground = true
        backgroundSoftTrimTask?.cancel()
        let capturedGen = sessionGeneration
        backgroundSoftTrimTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 300_000_000_000) // 5 minutes hidden/occluded
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.session != nil,
                  self.sessionGeneration == capturedGen,
                  self.isAppCoreInBackground else {
                return
            }
            self.backgroundSoftTrimTask = nil
            self.performSoftMemoryTrim(keepRecentUnpinned: 6)
        }
        guard let core = session?.core else { return }
        let previousTask = appLifecycleTask
        appLifecycleTask = Task { @MainActor [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self, self.session != nil, self.appLifecycleSequence == seq, self.isAppCoreInBackground else {
                return
            }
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
        for (hostId, detail) in fleet.hostDetailsById where !detail.replacedOptimisticAgents.isEmpty {
            reconcileReplacedOptimisticAgents(forHostId: hostId, detail: detail)
        }
        let liveHostIds = Set(fleet.hosts.map(\.hostId))
        pruneRemovedHosts(keeping: liveHostIds)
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

    public enum LocalDaemonRestartOutcome: Equatable, Sendable {
        case restarted
        case upgraded(version: String?)
        case noBundledSidecar(currentVersion: String?, targetVersion: String)
    }

    public static func resolveLocalDaemonRestartOutcome(
        result: FfiLocalDaemonSyncResult,
        expectingUpgradeTo targetVersion: String?
    ) -> LocalDaemonRestartOutcome {
        let trimmedTarget = targetVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let currentVer = result.daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.status == "updated" {
            return .upgraded(version: (currentVer?.isEmpty == false) ? currentVer : nil)
        }
        if !trimmedTarget.isEmpty,
           (result.source == "existing" || result.status == "skipped_dev") {
            let stillBehind: Bool = {
                guard let currentVer, !currentVer.isEmpty else { return true }
                return OrbitMacFleetUpgradePlanner.compareSemver(currentVer, trimmedTarget) < 0
            }()
            if stillBehind {
                return .noBundledSidecar(currentVersion: currentVer, targetVersion: trimmedTarget)
            }
        }
        return .restarted
    }

    @discardableResult
    public func restartLocalDaemon(expectingUpgradeTo targetVersion: String? = nil) async -> FfiLocalDaemonSyncResult? {
        guard let desktop = session?.desktop else {
            showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return nil
        }
        let isUpgradeAttempt = !(targetVersion?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        showToast(
            isUpgradeAttempt
                ? OrbitL10n.tr("Checking bundled orbit CLI…")
                : OrbitL10n.tr("Restarting local daemon…"),
            style: .info
        )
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
            switch Self.resolveLocalDaemonRestartOutcome(result: result, expectingUpgradeTo: targetVersion) {
            case let .upgraded(version):
                if let version {
                    showToast(OrbitL10n.fmt("Local daemon upgraded to v%@", version), style: .success)
                } else {
                    showToast(OrbitL10n.tr("Local daemon restarted"), style: .success)
                }
            case .noBundledSidecar:
                showToast(
                    OrbitL10n.tr("This local build has no bundled newer orbit CLI; update ~/.local/bin/orbit to upgrade."),
                    style: .warning,
                    durationSeconds: 5.5
                )
            case .restarted:
                showToast(OrbitL10n.tr("Local daemon restarted"), style: .success)
            }
            return result
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }
}
