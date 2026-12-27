import AppKit
import Foundation

// MARK: - Complete Sidebar, Conversation, Project & Workspace Mutations, Search & Sheet Launchers

extension OrbitMacAppStore {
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.syncDerivedActiveState()
            self.selectSession(hostId: hostId, agentId: agentId)
            self.showToast(OrbitL10n.tr("Session restored"), style: .success)
        }
    }

    public func deleteConversationPermanently(hostId: String, agentId: String) {
        guard let core = session?.core else { return }
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let preDeleteSibling = (activeScope == targetScope)
            ? nextSiblingSessionAfterRemoving(hostId: hostId, agentId: agentId)
            : nil
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.deleteAgent(hostId: hostId, agentId: agentId)
            }
            guard let self, self.session != nil else { return }
            let canonicalTarget = self.resolvedCanonicalScope(for: targetScope)
            let isStillSelected = self.activeScope == targetScope || self.activeScope == canonicalTarget
            let nextSibling = isStillSelected
                ? (preDeleteSibling ?? self.nextSiblingSessionAfterRemoving(hostId: hostId, agentId: canonicalTarget.agentId))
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
        let preReclaimSibling = (activeScope == targetScope)
            ? nextSiblingSessionAfterRemoving(hostId: hostId, agentId: agentId)
            : nil
        let title = conversationTitle(hostId: hostId, agentId: agentId)
        let draftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
        let preReclaimSnapshot = captureArchiveUndoSnapshot(
            hostId: hostId,
            agentId: agentId,
            title: title,
            draftKey: draftKey
        )
        Task { @MainActor [weak self] in
            do {
                let diskRecord: OrbitComposerDraftRecord? = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    var loaded: OrbitComposerDraftRecord? = nil
                    if preReclaimSnapshot.savedDraftRecord == nil,
                       !draftKey.isEmpty,
                       let raw = try? core.getComposerDraft(draftKey: draftKey),
                       let data = raw.data(using: .utf8) {
                        loaded = try? JSONDecoder().decode(OrbitComposerDraftRecord.self, from: data)
                    }
                    try desktop.harvestConversation(
                        hostId: hostId,
                        agentId: agentId,
                        summaryNote: summaryNote,
                        appendToWorkspaceBoard: appendToWorkspaceBoard
                    )
                    return loaded
                }
                guard let self, self.session != nil else { return }
                let finalSnapshot: OrbitMacPendingArchiveUndoRecord
                if let diskRecord, preReclaimSnapshot.savedDraftRecord == nil {
                    finalSnapshot = OrbitMacPendingArchiveUndoRecord(
                        hostId: preReclaimSnapshot.hostId,
                        agentId: preReclaimSnapshot.agentId,
                        title: preReclaimSnapshot.title,
                        draftKey: preReclaimSnapshot.draftKey,
                        savedDraftText: preReclaimSnapshot.savedDraftText.isEmpty
                            ? diskRecord.text
                            : preReclaimSnapshot.savedDraftText,
                        savedAttachments: preReclaimSnapshot.savedAttachments,
                        savedRichAttachments: preReclaimSnapshot.savedRichAttachments,
                        archivedAtMs: preReclaimSnapshot.archivedAtMs,
                        savedDraftRecord: diskRecord
                    )
                } else {
                    finalSnapshot = preReclaimSnapshot
                }
                self.recordPendingArchiveUndo(finalSnapshot)
                let canonicalTarget = self.resolvedCanonicalScope(for: targetScope)
                let isStillSelected = self.activeScope == targetScope || self.activeScope == canonicalTarget
                let nextSibling = isStillSelected
                    ? (preReclaimSibling ?? self.nextSiblingSessionAfterRemoving(hostId: hostId, agentId: canonicalTarget.agentId))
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
                await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
                await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
                await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
                guard let self, self.session != nil else { return }
                let hostId = project.hostId
                let projectDirs = project.directories.isEmpty ? [project.primaryCwd] : project.directories
                let projectWsIdSet = Set(project.workspaceIds)
                let hostDetail = self.fleet.hostDetailsById[hostId]

                var allIds: Set<String> = []
                var curatedWsIdsToArchive: Set<String> = []
                if archiveConversations {
                    for conv in (project.conversations + project.unclassifiedConversations + project.workspaces.flatMap(\.conversations))
                        where conv.agent.archivedAtRfc3339 == nil {
                        allIds.insert(conv.agent.agentId)
                    }
                    // Also capture any unarchived primary conversations filtered out of `project.conversations`
                    // when `ActiveUnread` or search filtering is currently active.
                    for ag in (hostDetail?.agents ?? []) where OrbitMacSidebarPresentation.isVisibleSidebarCard(ag) {
                        if (!ag.workspaceId.isEmpty && projectWsIdSet.contains(ag.workspaceId))
                            || OrbitMacSidebarPresentation.matchesProjectDirectories(
                                projectDirs,
                                primaryCwd: project.primaryCwd,
                                cwd: ag.cwd
                            ) {
                            allIds.insert(ag.agentId)
                        }
                    }
                    // Archive curated Mission Workspaces belonging to the removed project so empty
                    // curated workspace groups never recreate the deleted project in the sidebar.
                    for ws in project.workspaces where ws.isCurated && !ws.workspaceId.isEmpty {
                        curatedWsIdsToArchive.insert(ws.workspaceId)
                    }
                    for ws in (hostDetail?.workspaces ?? [])
                        where ws.isCurated && ws.archivedAtRfc3339 == nil && !ws.background {
                        let root = ws.projectRoot ?? ws.sourceCwd ?? ws.cwd
                        if projectWsIdSet.contains(ws.workspaceId)
                            || OrbitMacSidebarPresentation.matchesProjectDirectories(
                                projectDirs,
                                primaryCwd: project.primaryCwd,
                                cwd: root
                            ) {
                            curatedWsIdsToArchive.insert(ws.workspaceId)
                        }
                    }
                }

                if !allIds.isEmpty || !curatedWsIdsToArchive.isEmpty {
                    let capturedAgentIds = allIds
                    let capturedWsIds = curatedWsIdsToArchive
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        for aid in capturedAgentIds {
                            core.archiveAgent(hostId: hostId, agentId: aid)
                        }
                        for wsId in capturedWsIds {
                            core.archiveWorkspace(
                                hostId: hostId,
                                workspaceId: wsId,
                                keepAgentsUnclassified: false
                            )
                        }
                    }
                    guard self.session != nil else { return }
                }

                var archivedScopes = Set<OrbitSessionScopeKey>()
                for aid in allIds {
                    let scope = OrbitSessionScopeKey(hostId: hostId, agentId: aid)
                    let canonical = self.resolvedCanonicalScope(for: scope)
                    archivedScopes.insert(scope)
                    archivedScopes.insert(canonical)
                    self.stagePool.evict(scope)
                    if canonical != scope {
                        self.stagePool.evict(canonical)
                    }
                    self.purgeConversationClientState(
                        hostId: hostId,
                        agentId: aid,
                        clearPersistedDraft: true
                    )
                }

                // Remove `pinnedProjectId` plus any overlapping pinned `ClientProject` entries for this host.
                var pinnedIdsToRemove = Set<String>()
                if let pinnedId = project.pinnedProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !pinnedId.isEmpty {
                    pinnedIdsToRemove.insert(pinnedId)
                }
                for pinned in (self.fleet.overview?.projects ?? []) where pinned.hostId == hostId {
                    if pinned.directories.contains(where: { dir in
                        OrbitMacSidebarPresentation.matchesProjectDirectories(
                            projectDirs,
                            primaryCwd: project.primaryCwd,
                            cwd: dir
                        )
                    }) {
                        pinnedIdsToRemove.insert(pinned.projectId)
                    }
                }
                if !pinnedIdsToRemove.isEmpty {
                    let idsToDelete = Array(pinnedIdsToRemove)
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        for pid in idsToDelete {
                            try core.removeProject(projectId: pid)
                        }
                    }
                    guard self.session != nil else { return }
                }

                // Mark `primaryCwd` and all extra directories hidden, and clear collapsed state.
                var hiddenPatch: [String: Bool] = [:]
                let primaryHiddenKey = OrbitMacSidebarPresentation.projectHiddenLookupKey(
                    hostId: hostId,
                    primaryCwd: project.primaryCwd
                )
                self.sidebarPrefs.hiddenProjectKeys.insert(primaryHiddenKey)
                hiddenPatch[primaryHiddenKey] = true
                for dir in projectDirs {
                    let key = OrbitMacSidebarPresentation.projectHiddenLookupKey(
                        hostId: hostId,
                        primaryCwd: dir
                    )
                    self.sidebarPrefs.hiddenProjectKeys.insert(key)
                    hiddenPatch[key] = true
                }
                var collapsedPatch: [String: Bool] = [project.id: false]
                self.collapsedProjectIds.remove(project.id)
                for pid in pinnedIdsToRemove {
                    self.collapsedProjectIds.remove(pid)
                    collapsedPatch[pid] = false
                }

                // Evict `activeScope`, `draftCwd`, and `fleet.activeCwd` off the removed project so
                // `isActiveTarget` never resurrects the hidden project now or on a future `⌘N` draft.
                let fallbackProject = (self.fleet.sidebar?.projects ?? []).first { candidate in
                    guard candidate.id != project.id else { return false }
                    if candidate.hostId == hostId,
                       OrbitMacSidebarPresentation.matchesProjectDirectories(
                           projectDirs,
                           primaryCwd: project.primaryCwd,
                           cwd: candidate.primaryCwd
                       ) {
                        return false
                    }
                    let candKey = OrbitMacSidebarPresentation.projectHiddenLookupKey(
                        hostId: candidate.hostId,
                        primaryCwd: candidate.primaryCwd
                    )
                    return !self.sidebarPrefs.hiddenProjectKeys.contains(candKey)
                }
                let fallbackHostId = fallbackProject?.hostId ?? hostId
                let fallbackCwd = fallbackProject?.primaryCwd ?? "~"

                let wasActiveArchived = self.activeScope.map { archivedScopes.contains($0) } ?? false
                let wasActiveDraftInRemovedProject = self.isDraftNewSession
                    && self.fleet.selectedHostId == hostId
                    && (OrbitMacSidebarPresentation.matchesProjectDirectories(
                        projectDirs,
                        primaryCwd: project.primaryCwd,
                        cwd: self.activeCwd
                    ) || OrbitMacSidebarPresentation.matchesProjectDirectories(
                        projectDirs,
                        primaryCwd: project.primaryCwd,
                        cwd: self.draftCwd
                    ))

                if wasActiveArchived || wasActiveDraftInRemovedProject {
                    let nextSibling: OrbitSessionScopeKey? = wasActiveArchived
                        ? self.flattenedVisibleSidebarSessions().first { candidate in
                            guard !archivedScopes.contains(candidate) else { return false }
                            if candidate.hostId == hostId,
                               let cwd = self.resolvedConversationCwd(
                                   hostId: candidate.hostId,
                                   agentId: candidate.agentId
                               ),
                               OrbitMacSidebarPresentation.matchesProjectDirectories(
                                   projectDirs,
                                   primaryCwd: project.primaryCwd,
                                   cwd: cwd
                               ) {
                                return false
                            }
                            return true
                        }
                        : nil
                    self.activeStageStore = nil
                    if OrbitMacSidebarPresentation.matchesProjectDirectories(
                        projectDirs,
                        primaryCwd: project.primaryCwd,
                        cwd: self.draftCwd
                    ) {
                        self.draftCwd = fallbackCwd
                    }
                    if let nextSibling {
                        self.selectSession(hostId: nextSibling.hostId, agentId: nextSibling.agentId)
                    } else {
                        self.startNewSessionDraft(hostId: fallbackHostId, cwd: fallbackCwd)
                    }
                } else {
                    if OrbitMacSidebarPresentation.matchesProjectDirectories(
                        projectDirs,
                        primaryCwd: project.primaryCwd,
                        cwd: self.draftCwd
                    ) {
                        let replacementDraftCwd = self.activeAgent?.cwd ?? fallbackCwd
                        self.draftCwd = replacementDraftCwd.isEmpty ? "~" : replacementDraftCwd
                    }
                    if self.fleet.selectedHostId == hostId,
                       OrbitMacSidebarPresentation.matchesProjectDirectories(
                           projectDirs,
                           primaryCwd: project.primaryCwd,
                           cwd: self.fleet.activeCwd
                       ) {
                        let replacementActiveCwd = self.activeAgent?.cwd ?? fallbackCwd
                        self.fleet.selectSession(
                            hostId: self.fleet.selectedHostId,
                            agentId: self.fleet.selectedAgentId,
                            cwd: replacementActiveCwd.isEmpty ? "~" : replacementActiveCwd
                        )
                    }
                }

                self.enqueueUiPreferencesWrite(
                    patch: FfiClientUiPreferencesPatch(
                        collapsedProjectIds: collapsedPatch,
                        hiddenProjectKeys: hiddenPatch
                    ),
                    refreshSidebarAfter: true
                )
                if !pinnedIdsToRemove.isEmpty {
                    await self.fleet.refreshOverview(core: core)
                }
                if !allIds.isEmpty || !curatedWsIdsToArchive.isEmpty {
                    await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                }
                await self.fleet.refreshSidebar(core: core)
                self.syncDerivedActiveState()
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
            self.showToast(OrbitL10n.tr("Marked workspace conflict resolved"), style: .success)
        }
    }

    // MARK: - Combined Local + Remote FTS5 Message Search (`CMD-03` / `STG-FIND`)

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
            if let hostId, !hostId.isEmpty, hit.hostId != hostId { return false }
            if let agentId, !agentId.isEmpty, hit.agentId != agentId { return false }
            return true
        }
        var merged = localHits
        var seen = Set(localHits.map { "\($0.hostId)::\($0.agentId)::\($0.seq)" })

        let remoteTargetHostIds: [String] = {
            if let hostId, !hostId.isEmpty { return [hostId] }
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
                for await batch in group { collected.append(batch) }
                return collected
            }

            for hits in remoteHitBatches {
                for hit in hits {
                    if let hostId, !hostId.isEmpty, hit.hostId != hostId { continue }
                    if let agentId, !agentId.isEmpty, hit.agentId != agentId { continue }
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
        direction: FfiWorktreeHandoffDirection? = nil
    ) {
        let title = conversationTitle(hostId: hostId, agentId: agentId)
        let workspaceId = resolvedConversationWorkspaceId(hostId: hostId, agentId: agentId)
        let resolvedDirection: FfiWorktreeHandoffDirection = {
            if let direction { return direction }
            return inferWorktreeHandoffDirection(hostId: hostId, agentId: agentId)
        }()
        ui.worktreeHandoffRequest = OrbitMacWorktreeHandoffRequest(
            hostId: hostId,
            agentId: agentId,
            workspaceId: workspaceId,
            direction: resolvedDirection,
            title: title
        )
    }

    private func inferWorktreeHandoffDirection(
        hostId: String,
        agentId: String
    ) -> FfiWorktreeHandoffDirection {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let candidateAgent: FfiAgentCard? = {
            if let card = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId }) {
                return card
            }
            if let stageCard = stagePool.existingStoreUntracked(for: scope)?.agentCard {
                return stageCard
            }
            if let sidebar = fleet.sidebar {
                for item in sidebar.needsAttention + sidebar.pinnedConversations
                where item.hostId == hostId && item.agent.agentId == agentId {
                    return item.agent
                }
                for project in sidebar.projects where project.hostId == hostId {
                    for item in project.conversations + project.unclassifiedConversations
                    where item.agent.agentId == agentId {
                        return item.agent
                    }
                    for ws in project.workspaces {
                        if let item = ws.conversations.first(where: { $0.agent.agentId == agentId }) {
                            return item.agent
                        }
                    }
                }
            }
            return nil
        }()
        let hasWorktreeBranch = !(candidateAgent?.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasWorktreeBranch ? .worktreeToLocal : .localToWorktree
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
                    try core.exportAgentTranscript(hostId: hostId, agentId: agentId, options: options)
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
