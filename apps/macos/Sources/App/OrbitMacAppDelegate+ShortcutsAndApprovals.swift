import AppKit
import Foundation
import Observation

// MARK: - Shortcuts, Dock Approval Badge & Keyboard Approval Dispatch

extension OrbitMacAppDelegate {
    func installShortcutControllers() {
        let controller = OrbitMacShortcutController(store: appStore) { [weak self] dispatch in
            self?.handleShortcutDispatch(dispatch) ?? false
        }
        controller.install()
        shortcutController = controller
    }

    func observeShortcutRevision() {
        guard isObservingShortcuts else { return }
        withObservationTracking {
            _ = appStore.shortcuts.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingShortcuts else { return }
                OrbitMacMainMenu.install(delegate: self)
                OrbitMacMainMenu.syncQuickDispatchShortcut(
                    in: NSApp.mainMenu,
                    preset: self.preferences.globalHotkeyPreset
                )
                self.observeShortcutRevision()
            }
        }
    }

    /// Independently maintains Dock approval badge (`NSApp.dockTile.badgeLabel`), resets
    /// `activeApprovalShortcutIndex` on scope changes or shrinking approval counts, and clears
    /// delivered macOS Notification Center banners as soon as approvals resolve.
    func observeApprovalsAndDockBadge() {
        guard isObservingShortcuts else { return }
        let shouldTrackSidebarForDelivered = notificationController.hasDeliveredApprovals
        let snapshot = withObservationTracking {
            let totalPending = Int(appStore.fleet.totalPendingApprovals)
            let scope = appStore.activeScope
            let stagePerms = appStore.activeStageStore?.pendingPermissions ?? []
            if shouldTrackSidebarForDelivered {
                _ = appStore.fleet.sidebarSnapshotVersion
            }
            return (totalPending: totalPending, scope: scope, stagePerms: stagePerms)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingShortcuts else { return }
                self.observeApprovalsAndDockBadge()
            }
        }

        if snapshot.totalPending != lastAppliedDockBadgeCount {
            lastAppliedDockBadgeCount = snapshot.totalPending
            NSApp.dockTile.badgeLabel = snapshot.totalPending > 0 ? "\(snapshot.totalPending)" : nil
        }

        var unresolvedStageIds: Set<String> = []
        for item in snapshot.stagePerms {
            if case let .permissionRequest(_, requestId, _, _, _, _, resolvedDecision, _, _, _, _) = item,
               resolvedDecision == nil,
               !requestId.isEmpty {
                unresolvedStageIds.insert(requestId)
            }
        }

        if snapshot.scope != lastApprovalShortcutScope || unresolvedStageIds.count < lastApprovalShortcutCount {
            activeApprovalShortcutIndex = 0
        }
        lastApprovalShortcutScope = snapshot.scope
        lastApprovalShortcutCount = unresolvedStageIds.count

        // O(1) short-circuit: skip scanning `sidebar.needsAttention` and `hostDetailsById` on background
        // ticks whenever Notification Center holds zero delivered approval banners.
        guard notificationController.hasDeliveredApprovals else {
            return
        }

        var awaitingScopes: Set<String> = []
        if let sidebar = appStore.fleet.sidebar {
            for item in sidebar.needsAttention where item.agent.isAwaitingPermission {
                awaitingScopes.insert("\(item.hostId)::\(item.agent.agentId)")
            }
        }
        for (hostId, detail) in appStore.fleet.hostDetailsById {
            for agent in detail.agents where agent.isAwaitingPermission {
                awaitingScopes.insert("\(hostId)::\(agent.agentId)")
            }
        }
        let activeScopeKey = snapshot.scope.map { "\($0.hostId)::\($0.agentId)" }
        let activeStageIdsOrNil: Set<String>? = (appStore.activeStageStore?.hasLoadedStage == true)
            ? unresolvedStageIds
            : nil
        notificationController.reconcileDeliveredApprovals(
            awaitingScopes: awaitingScopes,
            activeStageScope: activeScopeKey,
            activeStagePendingRequestIds: activeStageIdsOrNil
        )
    }

    // MARK: - 26-Action Shortcut Dispatch, `⌘1–⌘9`, `⌘Z` Archive Undo, Zoom & Double-Esc Interrupt

    func handleShortcutDispatch(_ dispatch: OrbitMacShortcutDispatch) -> Bool {
        switch dispatch {
        case let .action(actionId):
            return handleShortcutAction(actionId)
        case let .selectSidebarThread(index):
            return appStore.selectVisibleSidebarThread(at: index)
        case .undoArchive:
            return appStore.undoLastArchive()
        case .zoomIn:
            zoomInAction(nil)
            return true
        case .zoomOut:
            zoomOutAction(nil)
            return true
        case .resetZoom:
            resetZoomAction(nil)
            return true
        case .doubleEscapeInterrupt:
            guard appStore.activeScope != nil else { return false }
            appStore.stopActiveAgent()
            appStore.showToast(OrbitL10n.tr("Interrupting active agent…"), style: .info, durationSeconds: 2.0)
            return true
        case .closeActiveInspectorTab:
            closeActiveSideTabAction(nil)
            return true
        case .prevInspectorTab:
            prevSideTabAction(nil)
            return true
        case .nextInspectorTab:
            nextSideTabAction(nil)
            return true
        case .focusInspectorFind:
            appStore.workbench.inspectorFindFocusNonce &+= 1
            return true
        case .reloadInspectorBrowser:
            appStore.workbench.browserReloadNonce &+= 1
            return true
        case .saveActiveEditorFile:
            saveActiveEditorFileAction(nil)
            return true
        }
    }

    private func handleShortcutAction(_ actionId: OrbitShortcutActionId) -> Bool {
        switch actionId {
        // Global / Navigation (10)
        case .commandPalette:
            toggleCommandPalette(nil)
            return true
        case .openWorkspaceDirectory:
            openWorkspaceDirectoryAction(nil)
            return true
        case .prevWorkspaceSession:
            return appStore.stepWorkspaceSession(delta: -1)
        case .nextWorkspaceSession:
            return appStore.stepWorkspaceSession(delta: 1)
        case .find:
            focusStageFindAction(nil)
            return true
        case .sidebarFilter:
            toggleSidebarFilterAction(nil)
            return true
        case .openSettings:
            openSettingsWindow(nil)
            return true
        case .newConversation:
            startNewSessionAction(nil)
            return true
        case .openGlobalOverview:
            openPersonalAgentAction(nil)
            return true
        case .nextAttention:
            return appStore.jumpToNextAttentionItem()

        // Panels (10)
        case .toggleSidebar:
            toggleSidebarAction(nil)
            return true
        case .toggleSidePanel:
            toggleInspectorAction(nil)
            return true
        case .newSideTab:
            newSideTabAction(nil)
            return true
        case .reopenClosedSideTab:
            reopenClosedSideTabAction(nil)
            return true
        case .toggleOverviewHud:
            toggleOverviewAction(nil)
            return true
        case .quickOpenFile:
            openQuickOpenAction(nil)
            return true
        case .toggleDiff:
            toggleDiffTabAction(nil)
            return true
        case .toggleTerminal:
            toggleTerminalTabAction(nil)
            return true
        case .toggleSideQuestion:
            toggleSideQuestionAction(nil)
            return true
        case .openExternalEditor:
            openExternalEditorAction(nil)
            return true

        // Composer (1)
        case .cycleMode:
            return cycleActiveSessionMode()

        // Approvals (5) — strictly enforces OrbitNotificationSafetyPolicy!
        case .approveAllow:
            return resolveActiveApprovalShortcut(kind: .allowOnce)
        case .approveAlways:
            return resolveActiveApprovalShortcut(kind: .allowAlways)
        case .approveDeny:
            return resolveActiveApprovalShortcut(kind: .deny)
        case .approvalPrev:
            return stepPendingApprovalShortcut(delta: -1)
        case .approvalNext:
            return stepPendingApprovalShortcut(delta: 1)
        }
    }

    private func cycleActiveSessionMode() -> Bool {
        guard appStore.workspacePanel == .conversation, !appStore.isActiveConversationPersonalAgent else {
            return false
        }
        let modes = OrbitMacComposerLogic.standardPermissionModes
        guard !modes.isEmpty else { return false }
        let current = appStore.effectiveComposerMode
        let nextIndex = modes.firstIndex(of: current).map { ($0 + 1) % modes.count } ?? 0
        let nextMode = modes[nextIndex]
        appStore.selectComposerMode(nextMode)
        appStore.showToast(
            OrbitL10n.fmt("Mode: %@", OrbitMacComposerLogic.permissionModeLabel(nextMode)),
            style: .info,
            durationSeconds: 1.8
        )
        return true
    }

    private enum ApprovalShortcutDecisionKind {
        case allowOnce
        case allowAlways
        case deny
    }

    private struct ActivePendingApprovalSnapshot {
        let requestId: String
        let title: String
        let commandOrPath: String
        let detail: FfiToolCallDetail
        let allowedDecisions: [String]
        let guardianAssessment: FfiGuardianAssessment?
        let planApproval: FfiPlanApprovalPayload?
    }

    private func activePendingApprovals() -> [ActivePendingApprovalSnapshot] {
        let currentScope = appStore.activeScope
        guard let stage = appStore.activeStageStore else {
            if currentScope != lastApprovalShortcutScope || lastApprovalShortcutCount > 0 {
                activeApprovalShortcutIndex = 0
            }
            lastApprovalShortcutScope = currentScope
            lastApprovalShortcutCount = 0
            return []
        }
        let resolved: [ActivePendingApprovalSnapshot] = stage.pendingPermissions.compactMap { item in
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
                return nil
            }
            return ActivePendingApprovalSnapshot(
                requestId: requestId,
                title: title,
                commandOrPath: commandOrPath,
                detail: detail,
                allowedDecisions: allowedDecisions,
                guardianAssessment: guardianAssessment,
                planApproval: planApproval
            )
        }
        if currentScope != lastApprovalShortcutScope || resolved.count < lastApprovalShortcutCount {
            activeApprovalShortcutIndex = 0
        }
        lastApprovalShortcutScope = currentScope
        lastApprovalShortcutCount = resolved.count
        return resolved
    }

    private func stepPendingApprovalShortcut(delta: Int) -> Bool {
        let pending = activePendingApprovals()
        if pending.count >= 2 {
            let count = pending.count
            activeApprovalShortcutIndex = ((activeApprovalShortcutIndex + delta) % count + count) % count
            let current = pending[activeApprovalShortcutIndex]
            appStore.showToast(
                OrbitL10n.fmt("Approval %d/%d: %@", activeApprovalShortcutIndex + 1, count, current.title),
                style: .info,
                durationSeconds: 1.8
            )
            return true
        }
        return appStore.jumpToNextAttentionItem()
    }

    private func resolveActiveApprovalShortcut(kind: ApprovalShortcutDecisionKind) -> Bool {
        let pending = activePendingApprovals()
        guard !pending.isEmpty else { return false }
        let idx = min(max(0, activeApprovalShortcutIndex), pending.count - 1)
        let entry = pending[idx]
        let toolName = OrbitMacAppStore.extractToolName(from: entry.detail)
        let argumentsJson = OrbitMacAppStore.extractToolArgumentsJson(from: entry.detail)
        let isPlan = entry.planApproval != nil
            || OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: entry.title,
                commandOrPath: entry.commandOrPath,
                toolName: toolName,
                argumentsJson: argumentsJson
            )
        let risk = OrbitMacAppStore.resolveEffectivePermissionRisk(
            guardianAssessment: entry.guardianAssessment,
            title: entry.title,
            commandOrPath: entry.commandOrPath,
            toolName: toolName
        )
        let humanOnly = entry.guardianAssessment?.decision == .requireHuman
        let allowToken = OrbitMacAppStore.resolveWireAllowDecision(from: entry.allowedDecisions)
        let denyToken = OrbitMacAppStore.resolveWireDenyDecision(from: entry.allowedDecisions)
        let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
            permissionRequestId: entry.requestId,
            isPlanApproval: isPlan,
            humanOnly: humanOnly,
            riskLevel: risk,
            allowDecision: allowToken,
            denyDecision: denyToken
        )

        switch kind {
        case .allowOnce:
            guard case let .inlineApproveDeny(resolvedAllow, _) = policy else {
                appStore.showToast(
                    OrbitL10n.tr("Review required — approve directly in conversation"),
                    style: .warning
                )
                return true
            }
            notificationController.removeDeliveredApprovalNotification(requestId: entry.requestId)
            appStore.resolvePermission(requestId: entry.requestId, decision: resolvedAllow)
            return true

        case .allowAlways:
            guard case let .inlineApproveDeny(resolvedAllow, _) = policy else {
                appStore.showToast(
                    OrbitL10n.tr("Review required — approve directly in conversation"),
                    style: .warning
                )
                return true
            }
            let sessionAllow = entry.allowedDecisions.first { raw in
                let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return norm == "allow_always"
                    || norm == "always_allow"
                    || norm == "allow_session"
                    || norm == "allow_for_session"
                    || norm == "accept_for_session"
            } ?? resolvedAllow
            notificationController.removeDeliveredApprovalNotification(requestId: entry.requestId)
            appStore.resolvePermission(requestId: entry.requestId, decision: sessionAllow)
            return true

        case .deny:
            guard case let .inlineApproveDeny(_, resolvedDeny) = policy else {
                appStore.showToast(
                    OrbitL10n.tr("Review required — decide directly in conversation"),
                    style: .warning
                )
                return true
            }
            notificationController.removeDeliveredApprovalNotification(requestId: entry.requestId)
            appStore.resolvePermission(requestId: entry.requestId, decision: resolvedDeny)
            return true
        }
    }
}
