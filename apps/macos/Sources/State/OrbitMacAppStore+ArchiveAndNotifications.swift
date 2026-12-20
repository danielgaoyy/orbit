import AppKit
import Foundation

// MARK: - Notification Safety Helpers, Transition Scanner, Lossless Archive Undo & Sidebar Stepping

extension OrbitMacAppStore {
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

    func scanNonApprovalNotificationTransitions() {
        guard onNotificationEvent != nil else { return }
        var liveAgentScopes = Set<String>()
        var liveGoalKeys = Set<String>()

        for (hostId, detail) in fleet.hostDetailsById {
            for agent in detail.agents where OrbitMacSidebarPresentation.isVisibleSidebarCard(agent) {
                let scopeKey = "\(hostId)::\(agent.agentId)"
                liveAgentScopes.insert(scopeKey)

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
                liveGoalKeys.insert(goalKey)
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

        notifications.pruneToLiveScopes(liveAgentScopes: liveAgentScopes, liveGoalKeys: liveGoalKeys)
    }

    // MARK: - Lossless Full-Draft Archive Undo & Chrome-Style Next-Sibling Navigation

    func captureArchiveUndoSnapshot(
        hostId: String,
        agentId: String,
        title: String,
        draftKey: String,
        diskFallbackRecord: OrbitComposerDraftRecord? = nil
    ) -> OrbitMacPendingArchiveUndoRecord {
        if composer.activeDraftKey == draftKey {
            hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: draftKey)
        }
        let savedRecord = composer.cachedDraftRecord(forKey: draftKey) ?? diskFallbackRecord
        let savedText = savedRecord?.text ?? composer.cachedDraftText(forKey: draftKey)
        let savedAttachments = attachmentsByDraftKey[draftKey] ?? []
        let savedRichAttachments = richAttachments(forDraftKey: draftKey)
        return OrbitMacPendingArchiveUndoRecord(
            hostId: hostId,
            agentId: agentId,
            title: title,
            draftKey: draftKey,
            savedDraftText: savedText,
            savedAttachments: savedAttachments,
            savedRichAttachments: savedRichAttachments,
            archivedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            savedDraftRecord: savedRecord
        )
    }

    public func archiveConversation(hostId: String, agentId: String) {
        guard let core = session?.core else { return }
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let preArchiveSibling = (activeScope == targetScope)
            ? nextSiblingSessionAfterRemoving(hostId: hostId, agentId: agentId)
            : nil
        let title = conversationTitle(hostId: hostId, agentId: agentId)
        let draftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
        let preArchiveSnapshot = captureArchiveUndoSnapshot(
            hostId: hostId,
            agentId: agentId,
            title: title,
            draftKey: draftKey
        )
        recordPendingArchiveUndo(preArchiveSnapshot)

        Task { @MainActor [weak self] in
            let diskRecord: OrbitComposerDraftRecord? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                var loaded: OrbitComposerDraftRecord? = nil
                if preArchiveSnapshot.savedDraftRecord == nil,
                   !draftKey.isEmpty,
                   let raw = try? core.getComposerDraft(draftKey: draftKey),
                   let data = raw.data(using: .utf8) {
                    loaded = try? JSONDecoder().decode(OrbitComposerDraftRecord.self, from: data)
                }
                core.archiveAgent(hostId: hostId, agentId: agentId)
                return loaded
            }
            guard let self, self.session != nil else { return }
            if let diskRecord,
               self.ui.lastArchivedUndo?.hostId == hostId,
               self.ui.lastArchivedUndo?.agentId == agentId {
                self.recordPendingArchiveUndo(
                    OrbitMacPendingArchiveUndoRecord(
                        hostId: preArchiveSnapshot.hostId,
                        agentId: preArchiveSnapshot.agentId,
                        title: preArchiveSnapshot.title,
                        draftKey: preArchiveSnapshot.draftKey,
                        savedDraftText: preArchiveSnapshot.savedDraftText.isEmpty
                            ? diskRecord.text
                            : preArchiveSnapshot.savedDraftText,
                        savedAttachments: preArchiveSnapshot.savedAttachments,
                        savedRichAttachments: preArchiveSnapshot.savedRichAttachments,
                        archivedAtMs: preArchiveSnapshot.archivedAtMs,
                        savedDraftRecord: diskRecord
                    )
                )
            }
            let canonicalTarget = self.resolvedCanonicalScope(for: targetScope)
            let isStillSelected = self.activeScope == targetScope || self.activeScope == canonicalTarget
            let nextSibling = isStillSelected
                ? (preArchiveSibling ?? self.nextSiblingSessionAfterRemoving(hostId: hostId, agentId: canonicalTarget.agentId))
                : nil
            self.stagePool.evict(targetScope)
            if canonicalTarget != targetScope {
                self.stagePool.evict(canonicalTarget)
            }
            self.purgeConversationClientState(hostId: hostId, agentId: agentId, clearPersistedDraft: true)
            if isStillSelected {
                if let nextSibling {
                    self.selectSession(hostId: nextSibling.hostId, agentId: nextSibling.agentId)
                } else {
                    self.startNewSessionDraft(hostId: hostId)
                }
            }
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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

    func recordPendingArchiveUndo(_ record: OrbitMacPendingArchiveUndoRecord) {
        ui.lastArchivedUndo = record
        ui.undoArchiveClearTask?.cancel()
        ui.undoArchiveClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            if self?.ui.lastArchivedUndo?.hostId == record.hostId
                && self?.ui.lastArchivedUndo?.agentId == record.agentId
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
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let restoredRecord: OrbitComposerDraftRecord? = {
                if var full = record.savedDraftRecord {
                    full.updatedAtMs = nowMs
                    return full.isEmpty ? nil : full
                }
                guard !record.savedDraftText.isEmpty else { return nil }
                return OrbitComposerDraftRecord(text: record.savedDraftText, updatedAtMs: nowMs)
            }()
            let draftJson: String? = {
                guard !record.draftKey.isEmpty,
                      let restoredRecord,
                      let data = try? JSONEncoder().encode(restoredRecord) else {
                    return nil
                }
                return String(data: data, encoding: .utf8)
            }()

            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.unarchiveAgent(hostId: record.hostId, agentId: record.agentId)
                if let draftJson {
                    try? core.setComposerDraft(draftKey: record.draftKey, draftJson: draftJson)
                }
            }
            guard let self, self.session != nil else { return }

            if !record.draftKey.isEmpty {
                self.composer.clearDraft(forKey: record.draftKey, core: nil)
                if !record.savedAttachments.isEmpty {
                    self.attachmentsByDraftKey[record.draftKey] = record.savedAttachments
                }
                if !record.savedRichAttachments.isEmpty {
                    self.composerParity.richAttachmentsByDraftKey[record.draftKey] = record.savedRichAttachments
                }
            }

            await self.refreshAndReconcileHostDetail(hostId: record.hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.syncDerivedActiveState()
            self.selectSession(hostId: record.hostId, agentId: record.agentId)

            if !record.draftKey.isEmpty {
                await self.composer.switchScope(to: record.draftKey, core: core)
                if let restoredRecord, self.composer.activeDraftKey == record.draftKey {
                    if self.composer.text.isEmpty && !restoredRecord.text.isEmpty {
                        self.composer.text = restoredRecord.text
                    }
                    if self.composer.slashDirectiveRaw == nil, let dir = restoredRecord.slashDirectiveRaw {
                        self.composer.slashDirectiveRaw = dir
                        self.composerParity.activeSlashDirective = OrbitSlashDirectiveKind.parse(dir)
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.inlineMentionsJson),
                       let mentions = restoredRecord.inlineMentionsJson {
                        self.composer.inlineMentionsJson = mentions
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.pastedAttachmentsJson),
                       let pastes = restoredRecord.pastedAttachmentsJson {
                        self.composer.pastedAttachmentsJson = pastes
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.diffQuotesJson),
                       let quotes = restoredRecord.diffQuotesJson {
                        self.composer.diffQuotesJson = quotes
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.attachmentsJson),
                       let atts = restoredRecord.attachmentsJson {
                        self.composer.attachmentsJson = atts
                    }
                    if (self.composer.sideQuestionDraft?.isEmpty ?? true),
                       let btw = restoredRecord.sideQuestionDraft {
                        self.composer.sideQuestionDraft = btw
                    }
                }
                if !record.savedAttachments.isEmpty || !record.savedRichAttachments.isEmpty {
                    self.syncRichAttachmentsToDraftStore(forDraftKey: record.draftKey)
                } else {
                    self.hydrateComposerScopeStateAfterSwitch(forDraftKey: record.draftKey)
                }
            }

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

        for item in sidebar.needsAttention { appendVisible(item) }
        for item in sidebar.pinnedConversations { appendVisible(item) }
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

    @discardableResult
    public func selectVisibleSidebarThread(at oneBasedIndex: Int) -> Bool {
        let idx = oneBasedIndex - 1
        let items = flattenedVisibleSidebarSessions()
        guard idx >= 0 && idx < items.count else { return false }
        let target = items[idx]
        selectSession(hostId: target.hostId, agentId: target.agentId)
        return true
    }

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

    public func selectSession(hostId: String, agentId: String, jumpToSeq: UInt64?) {
        selectSession(hostId: hostId, agentId: agentId)
        if let jumpToSeq, jumpToSeq > 0 {
            let canonical = resolvedCanonicalScope(for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId))
            ui.requestJump(hostId: canonical.hostId, agentId: canonical.agentId, seq: jumpToSeq)
        }
    }

    public func selectCuratedWorkspacePrimarySession(hostId: String, workspace: FfiSidebarWorkspaceGroup) {
        let candidates = workspace.conversations.filter { OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent) }
        guard !candidates.isEmpty else {
            composerParity.draftWorkspaceId = workspace.workspaceId.isEmpty ? nil : workspace.workspaceId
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
}
