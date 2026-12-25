import AppKit
import SwiftUI

// MARK: - Reference-Typed Action Router & Unified AppKit NSMenu Builder

/// Reference-typed action router passed to `Equatable` sidebar leaf rows so leaf views hold zero
/// closure props and subscribe to zero `@Observable` store properties (clicking a conversation
/// re-evaluates ONLY the 2 changed rows instead of the entire sidebar).
@MainActor
final class OrbitMacSidebarActionRouter {
    weak var store: OrbitMacAppStore?
    weak var preferences: OrbitMacWindowPreferences?
    var structuralIndex: OrbitMacSidebarStructuralIndex?
    var inlineDragController: OrbitMacSidebarInlineDragController?
    var currentFlatRows: [OrbitSidebarFlatRow] = []
    var currentSizing: OrbitMacNativeSidebarSizing = OrbitMacNativeSidebarMetrics.shared.sizing
    var onNewSession: (_ hostId: String?, _ cwd: String?) -> Void = { _, _ in }

    /// Lazily recorded when an active `.draggable` session starts so hover drop indicators can
    /// render at `.top` (`.before`) vs `.bottom` (`.after`) and suppress no-op self/adjacent indicators.
    var activeDragPayload: OrbitSidebarDragPayload?
    private let dragLifecycleMonitor = OrbitEventMonitorHolder()

    func clearActiveDragPayload() {
        activeDragPayload = nil
        dragLifecycleMonitor.invalidate()
    }

    func armDragLifecycleMonitor() {
        dragLifecycleMonitor.installLocal(matching: [.leftMouseUp, .mouseMoved, .keyDown]) { [weak self] event in
            let shouldClear: Bool = {
                switch event.type {
                case .leftMouseUp:
                    return true
                case .keyDown:
                    return event.keyCode == 53 // Escape cancels AppKit drag session
                case .mouseMoved:
                    return (NSEvent.pressedMouseButtons & 1) == 0
                default:
                    return false
                }
            }()
            if shouldClear {
                MainActor.assumeIsolated {
                    self?.clearActiveDragPayload()
                }
            }
            return event
        }
    }

    private func presentConfirmationAlert(
        _ alert: NSAlert,
        onResponse: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        if let anchorWindow = OrbitProjectFolderPicker.resolveSheetAnchorWindow(),
           anchorWindow.attachedSheet == nil {
            alert.beginSheetModal(for: anchorWindow) { response in
                Task { @MainActor in
                    onResponse(response)
                }
            }
        } else {
            onResponse(alert.runModal())
        }
    }

    func bind(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        structuralIndex: OrbitMacSidebarStructuralIndex,
        onNewSession: @escaping (_ hostId: String?, _ cwd: String?) -> Void
    ) {
        if self.store !== store {
            self.store = store
        }
        if self.preferences !== preferences {
            self.preferences = preferences
        }
        self.structuralIndex = structuralIndex
        self.onNewSession = onNewSession
    }

    // MARK: Lookup & Lazy Tooltip

    func project(forId projectId: String?) -> FfiSidebarProjectGroup? {
        guard let projectId, !projectId.isEmpty else { return nil }
        if let cached = structuralIndex?.projectById[projectId] {
            return cached
        }
        return store?.fleet.sidebar?.projects.first(where: { $0.id == projectId })
    }

    func conversationTooltip(for model: OrbitSidebarConversationRowModel) -> String {
        if !model.tooltip.isEmpty {
            return model.tooltip
        }
        guard let conv = structuralIndex?.conversationByKey[model.threadKey] else {
            return model.title
        }
        let projectName = structuralIndex?.projectNameByThreadKey[model.threadKey]
        let hostName = (structuralIndex?.multiHost == true)
            ? structuralIndex?.hostsById[model.hostId]?.displayName
            : nil
        return OrbitMacSidebarPresentation.buildConversationTooltip(
            conversation: conv,
            title: model.title,
            projectName: projectName,
            hostDisplayName: hostName,
            hasUnsentDraft: model.hasUnsentDraft
        )
    }

    // MARK: Selection & Navigation

    func scheduleHoverPrewarm(hostId: String, agentId: String) {
        store?.scheduleHoverPrewarm(hostId: hostId, agentId: agentId)
    }

    func cancelHoverPrewarm(hostId: String, agentId: String) {
        store?.cancelHoverPrewarm(hostId: hostId, agentId: agentId)
    }

    func prewarmSessionNow(hostId: String, agentId: String) {
        store?.prewarmSession(hostId: hostId, agentId: agentId, lane: .userInitiated)
    }

    func selectSession(hostId: String, agentId: String) {
        guard let store else { return }
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true,
           let active = store.activeScope,
           !(active.hostId == hostId && active.agentId == agentId) {
            let title = structuralIndex?.conversationByKey[
                OrbitMacSidebarPresentation.threadKey(hostId: hostId, agentId: agentId)
            ].map { OrbitMacSidebarPresentation.effectiveTitle(for: $0.agent) } ?? agentId
            store.openInspectorTab(.peerSplit, title: title, targetId: "\(hostId)::\(agentId)")
            return
        }
        store.selectSession(hostId: hostId, agentId: agentId, revealInSidebar: false)
    }

    func canOpenInPeerSplit(hostId: String, agentId: String) -> Bool {
        guard let active = store?.activeScope else { return false }
        return !(active.hostId == hostId && active.agentId == agentId)
    }

    func openInPeerSplit(hostId: String, agentId: String, title: String) {
        guard let store else { return }
        store.openInspectorTab(.peerSplit, title: title, targetId: "\(hostId)::\(agentId)")
    }

    func selectCuratedWorkspace(_ model: OrbitSidebarWorkspaceHeaderModel) {
        guard let store else { return }
        let wsKey = OrbitMacSidebarPresentation.workspaceKey(hostId: model.hostId, workspaceId: model.workspaceId)
        if model.isCurated, let ws = structuralIndex?.workspaceByKey[wsKey] {
            store.selectCuratedWorkspacePrimarySession(hostId: model.hostId, workspace: ws)
        } else {
            store.toggleWorkspaceCollapsed(model.workspaceId)
        }
    }

    func toggleWorkspaceExpanded(_ model: OrbitSidebarWorkspaceHeaderModel) {
        guard let store else { return }
        let wsKey = OrbitMacSidebarPresentation.workspaceKey(hostId: model.hostId, workspaceId: model.workspaceId)
        if let ws = structuralIndex?.workspaceByKey[wsKey] {
            store.toggleCuratedOrLegacyWorkspaceExpanded(ws)
        } else {
            store.toggleWorkspaceCollapsed(model.workspaceId)
        }
    }

    func openWorkspaceMissionBoard(_ model: OrbitSidebarWorkspaceHeaderModel) {
        guard let store else { return }
        let wsKey = OrbitMacSidebarPresentation.workspaceKey(hostId: model.hostId, workspaceId: model.workspaceId)
        if let ws = structuralIndex?.workspaceByKey[wsKey] {
            let alreadyInWorkspace = store.activeScope?.hostId == model.hostId
                && store.activeAgent?.workspaceId == model.workspaceId
            if !alreadyInWorkspace {
                store.selectCuratedWorkspacePrimarySession(hostId: model.hostId, workspace: ws)
            }
        }
        store.openInspectorTab(.board, title: OrbitL10n.tr("Board"))
    }

    // MARK: Conversation Mutations & Target-Scoped Inline Rename

    func archiveConversation(hostId: String, agentId: String) {
        store?.archiveConversation(hostId: hostId, agentId: agentId)
    }

    func setPinned(hostId: String, agentId: String, pinned: Bool) {
        store?.setConversationPinned(hostId: hostId, agentId: agentId, pinned: pinned)
    }

    func setUnread(hostId: String, agentId: String, unread: Bool) {
        store?.setConversationUnread(hostId: hostId, agentId: agentId, unread: unread)
    }

    func beginInlineRenameConversation(model: OrbitSidebarConversationRowModel) {
        store?.ui.inlineRenameTarget = .conversation(
            hostId: model.hostId,
            agentId: model.agentId,
            currentTitle: model.title
        )
    }

    func commitInlineRenameConversation(
        hostId: String,
        agentId: String,
        currentTitle: String? = nil,
        newTitle: String
    ) {
        if case let .conversation(activeHostId, activeAgentId, _) = store?.ui.inlineRenameTarget,
           activeHostId == hostId && activeAgentId == agentId {
            store?.ui.inlineRenameTarget = nil
        }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let currentTitle, trimmed == currentTitle {
            return
        }
        store?.renameConversation(hostId: hostId, agentId: agentId, newTitle: trimmed)
    }

    func cancelInlineRenameConversation(hostId: String, agentId: String) {
        if case let .conversation(activeHostId, activeAgentId, _) = store?.ui.inlineRenameTarget,
           activeHostId == hostId && activeAgentId == agentId {
            store?.ui.inlineRenameTarget = nil
        }
    }

    func cancelInlineRename() {
        store?.ui.inlineRenameTarget = nil
    }

    func forkConversation(hostId: String, agentId: String, worktree: Bool) {
        guard let store, let core = store.session?.core else {
            store?.showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        Task { @MainActor [weak store] in
            do {
                let result: FfiForkAgentResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.forkAgentRequest(
                        req: FfiForkAgentRequest(
                            hostId: hostId,
                            sourceAgentId: agentId,
                            upToSeq: nil,
                            worktree: worktree,
                            branch: nil,
                            baseRef: nil,
                            title: nil,
                            initialPrompt: nil
                        )
                    )
                }
                guard let store, store.session != nil else { return }
                await store.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                await store.fleet.refreshSidebar(core: core)
                store.selectSession(hostId: hostId, agentId: result.agent.agentId)
                store.showToast(
                    worktree
                        ? OrbitL10n.tr("Forked conversation in new worktree")
                        : OrbitL10n.tr("Forked conversation"),
                    style: .success
                )
            } catch {
                store?.lastActionError = error.localizedDescription
                store?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    func curatedWorkspaces(forProjectId projectId: String?) -> [FfiSidebarWorkspaceGroup] {
        guard let project = project(forId: projectId) else {
            return []
        }
        return project.workspaces.filter(\.isCurated)
    }

    func moveConversationToWorkspace(
        hostId: String,
        agentId: String,
        targetWorkspaceId: String?,
        makeUnclassified: Bool = false
    ) {
        store?.moveConversationToWorkspace(
            hostId: hostId,
            agentId: agentId,
            targetWorkspaceId: targetWorkspaceId,
            makeUnclassified: makeUnclassified
        )
    }

    func beginInlineCreateGroup(
        projectId: String,
        hostId: String,
        projectRoot: String,
        moveAgentId: String? = nil
    ) {
        guard let store else { return }
        if store.collapsedProjectIds.contains(projectId) {
            store.toggleProjectCollapsed(projectId)
        }
        store.ui.inlineCreateGroupTarget = OrbitMacInlineCreateGroupTarget(
            projectId: projectId,
            hostId: hostId,
            projectRoot: projectRoot,
            moveAgentId: moveAgentId
        )
    }

    func commitInlineCreateGroup(
        hostId: String,
        projectRoot: String,
        title: String,
        moveAgentId: String?
    ) {
        store?.ui.inlineCreateGroupTarget = nil
        store?.createMissionWorkspace(
            hostId: hostId,
            sourceCwd: projectRoot,
            title: title,
            moveAgentId: moveAgentId
        )
    }

    func cancelInlineCreateGroup() {
        store?.ui.inlineCreateGroupTarget = nil
    }

    func summarizeConversation(hostId: String, agentId: String) {
        store?.summarizeConversation(hostId: hostId, agentId: agentId)
    }

    func openExportTranscript(hostId: String, agentId: String) {
        store?.openExportTranscriptSheet(hostId: hostId, agentId: agentId)
    }

    func copyConversationTranscript(hostId: String, agentId: String) {
        store?.copyConversationTranscript(hostId: hostId, agentId: agentId)
    }

    func openCopyCodeBlocks(hostId: String, agentId: String) {
        store?.openCopyCodeBlocksSheet(hostId: hostId, agentId: agentId)
    }

    func openWorktreeHandoff(hostId: String, agentId: String, direction: FfiWorktreeHandoffDirection) {
        store?.openWorktreeHandoffSheet(hostId: hostId, agentId: agentId, direction: direction)
    }

    func copyText(_ text: String, toastMessage: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        store?.showToast(toastMessage, style: .info)
    }

    func detachConversation(hostId: String, agentId: String) {
        store?.detachConversation(hostId: hostId, agentId: agentId)
    }

    func reclaimConversation(hostId: String, agentId: String) {
        store?.reclaimConversation(hostId: hostId, agentId: agentId)
    }

    func confirmDeleteConversation(model: OrbitSidebarConversationRowModel) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = OrbitL10n.fmt("Delete \"%@\" permanently?", model.title)
        if model.isForegroundRunning {
            alert.informativeText = OrbitL10n.tr(
                "This conversation is currently running and will be interrupted and permanently removed. Files on disk will not be modified."
            )
        } else {
            alert.informativeText = OrbitL10n.tr(
                "This conversation and its history will be permanently removed. Files on disk will not be modified."
            )
        }
        let deleteBtn = alert.addButton(withTitle: OrbitL10n.tr("Delete Permanently"))
        deleteBtn.hasDestructiveAction = true
        alert.addButton(withTitle: OrbitL10n.tr("Cancel"))
        let hostId = model.hostId
        let agentId = model.agentId
        presentConfirmationAlert(alert) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.store?.deleteConversationPermanently(hostId: hostId, agentId: agentId)
            }
        }
    }

    // MARK: Project Mutations

    func toggleProjectCollapsed(_ projectId: String) {
        store?.toggleProjectCollapsed(projectId)
    }

    func toggleWorkspaceCollapsed(_ workspaceId: String) {
        store?.toggleWorkspaceCollapsed(workspaceId)
    }

    func setProjectShowMore(_ projectId: String, expanded: Bool) {
        store?.setProjectShowMore(projectId, expanded: expanded)
    }

    func startNewSession(hostId: String?, cwd: String?) {
        onNewSession(hostId, cwd)
    }

    func reconnectHost(_ hostId: String) {
        store?.reconnectHost(hostId: hostId)
    }

    func beginInlineRenameProject(model: OrbitSidebarProjectHeaderModel) {
        store?.ui.inlineRenameTarget = .project(
            projectId: model.projectId,
            hostId: model.hostId,
            cwd: model.primaryCwd,
            currentName: model.name
        )
    }

    func commitInlineRenameProject(
        projectId: String,
        currentName: String? = nil,
        newName: String
    ) {
        if case let .project(activeProjectId, _, _, _) = store?.ui.inlineRenameTarget,
           activeProjectId == projectId {
            store?.ui.inlineRenameTarget = nil
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let currentName, trimmed == currentName {
            return
        }
        guard let project = self.project(forId: projectId) else { return }
        store?.renameProject(project, newName: trimmed)
    }

    func cancelInlineRenameProject(projectId: String) {
        if case let .project(activeProjectId, _, _, _) = store?.ui.inlineRenameTarget,
           activeProjectId == projectId {
            store?.ui.inlineRenameTarget = nil
        }
    }

    func organizeProjectWorkspaces(model: OrbitSidebarProjectHeaderModel) {
        store?.organizeProjectWorkspaces(
            hostId: model.hostId,
            projectRoot: model.primaryCwd,
            agentIds: model.unclassifiedAgentIds,
            autoApply: true
        )
    }

    // MARK: External Editors (Full Local OrbitExternalEditorService + Safe Remote SSH Mapping)

    /// Maps an editor identifier to an SSH-capable `FfiExternalEditorKind` without ever falsely
    /// mapping non-Cursor editors (like Xcode, Antigravity, Sublime, Ghostty, iTerm2, Warp) to `.cursor`.
    func resolveRemoteSshEditorKind(preferredEditorId: String?) -> FfiExternalEditorKind {
        OrbitExternalEditorService.resolveRemoteSshEditorKind(
            preferredEditorId: preferredEditorId ?? preferences?.preferredExternalEditor
        )
    }

    func openInExternalEditor(
        editor: FfiExternalEditorKind? = nil,
        editorId: String? = nil,
        cwd: String,
        isLocalHost: Bool,
        sshAlias: String?
    ) {
        guard let store else { return }
        OrbitExternalEditorService.openWorkspaceOrFile(
            store: store,
            preferences: preferences,
            pathOrCwd: cwd,
            line: nil,
            explicitIsLocalHost: isLocalHost,
            explicitSshAlias: sshAlias,
            explicitEditorId: editorId,
            explicitFfiKind: editor
        )
    }

    func revealInFinder(path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        if NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded) {
            return
        }
        _ = OrbitExternalEditorService.open(path: path, line: nil, preferredEditorId: "finder")
    }

    func confirmRemoveOrHideProject(model: OrbitSidebarProjectHeaderModel) {
        guard let project = self.project(forId: model.projectId) else { return }
        let hostDetail = store?.fleet.hostDetailsById[project.hostId]
        let wsIdSet = Set(project.workspaceIds)
        let activeAgentsFromDetail = (hostDetail?.agents ?? []).filter { ag in
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(ag) else { return false }
            if !ag.workspaceId.isEmpty && wsIdSet.contains(ag.workspaceId) {
                return true
            }
            return OrbitMacSidebarPresentation.matchesProjectDirectories(
                project.directories,
                primaryCwd: project.primaryCwd,
                cwd: ag.cwd
            )
        }
        var activeAgentIds = Set(
            (project.conversations + project.unclassifiedConversations + project.workspaces.flatMap(\.conversations))
                .filter { OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent) }
                .map(\.agent.agentId)
        )
        for ag in activeAgentsFromDetail {
            activeAgentIds.insert(ag.agentId)
        }
        let hasActiveCuratedWorkspaces = project.workspaces.contains(where: \.isCurated)
            || (hostDetail?.workspaces ?? []).contains { ws in
                guard ws.isCurated, ws.archivedAtRfc3339 == nil, !ws.background else { return false }
                if wsIdSet.contains(ws.workspaceId) { return true }
                let root = ws.projectRoot ?? ws.sourceCwd ?? ws.cwd
                return OrbitMacSidebarPresentation.matchesProjectDirectories(
                    project.directories,
                    primaryCwd: project.primaryCwd,
                    cwd: root
                )
            }
        let totalActiveCount = max(model.activeConversationCount, activeAgentIds.count)
        let hasActiveContent = totalActiveCount > 0 || hasActiveCuratedWorkspaces

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = OrbitL10n.fmt("Remove project \"%@\"?", model.name)
        let summary: String
        if model.runningConversationCount > 0 {
            summary = OrbitL10n.fmt(
                "%d active conversation(s), %d currently running. Files on disk will not be modified.",
                totalActiveCount,
                model.runningConversationCount
            )
        } else if totalActiveCount > 0 {
            summary = OrbitL10n.fmt(
                "%d active conversation(s). Files on disk will not be modified.",
                totalActiveCount
            )
        } else {
            summary = OrbitL10n.tr("Files on disk will not be modified.")
        }
        alert.informativeText = summary

        let pinnedId = project.pinnedProjectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPinnedId = (pinnedId?.isEmpty == false)

        if hasActiveContent {
            let archiveBtn = alert.addButton(withTitle: OrbitL10n.tr("Remove & Archive Conversations"))
            archiveBtn.hasDestructiveAction = true
            if hasPinnedId {
                alert.addButton(withTitle: OrbitL10n.tr("Unpin Project"))
            }
            alert.addButton(withTitle: OrbitL10n.tr("Cancel"))

            presentConfirmationAlert(alert) { [weak self] response in
                switch response {
                case .alertFirstButtonReturn:
                    self?.store?.hideOrDeleteProject(project, archiveConversations: true)
                case .alertSecondButtonReturn where hasPinnedId:
                    if let pinnedId {
                        Task { @MainActor in
                            await self?.store?.removePinnedProject(projectId: pinnedId)
                        }
                    }
                default:
                    break
                }
            }
        } else {
            let removeBtn = alert.addButton(withTitle: OrbitL10n.tr("Remove Project"))
            removeBtn.hasDestructiveAction = true
            alert.addButton(withTitle: OrbitL10n.tr("Cancel"))

            presentConfirmationAlert(alert) { [weak self] response in
                if response == .alertFirstButtonReturn {
                    self?.store?.hideOrDeleteProject(project, archiveConversations: true)
                }
            }
        }
    }

    // MARK: Workspace Mutations

    func spawnWorkspacePeer(model: OrbitSidebarWorkspaceHeaderModel) {
        store?.spawnWorkspacePeer(
            hostId: model.hostId,
            workspaceId: model.workspaceId,
            cwd: model.cwd
        )
    }

    func beginInlineRenameWorkspace(model: OrbitSidebarWorkspaceHeaderModel) {
        store?.ui.inlineRenameTarget = .workspace(
            hostId: model.hostId,
            workspaceId: model.workspaceId,
            currentTitle: model.title
        )
    }

    func commitInlineRenameWorkspace(
        hostId: String,
        workspaceId: String,
        currentTitle: String? = nil,
        newTitle: String
    ) {
        if case let .workspace(activeHostId, activeWsId, _) = store?.ui.inlineRenameTarget,
           activeHostId == hostId && activeWsId == workspaceId {
            store?.ui.inlineRenameTarget = nil
        }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let currentTitle, trimmed == currentTitle {
            return
        }
        store?.renameWorkspace(hostId: hostId, workspaceId: workspaceId, title: trimmed)
    }

    func cancelInlineRenameWorkspace(hostId: String, workspaceId: String) {
        if case let .workspace(activeHostId, activeWsId, _) = store?.ui.inlineRenameTarget,
           activeHostId == hostId && activeWsId == workspaceId {
            store?.ui.inlineRenameTarget = nil
        }
    }

    func siblingCuratedWorkspaces(for model: OrbitSidebarWorkspaceHeaderModel) -> [FfiSidebarWorkspaceGroup] {
        curatedWorkspaces(forProjectId: model.projectId)
            .filter { $0.workspaceId != model.workspaceId }
    }

    func confirmMergeWorkspace(
        source: OrbitSidebarWorkspaceHeaderModel,
        target: FfiSidebarWorkspaceGroup
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = OrbitL10n.fmt("Merge \"%@\" into \"%@\"?", source.title, target.title)
        alert.informativeText = OrbitL10n.tr(
            "All conversations will be moved into the target workspace and the source workspace will be archived."
        )
        alert.addButton(withTitle: OrbitL10n.tr("Merge"))
        alert.addButton(withTitle: OrbitL10n.tr("Cancel"))
        let hostId = source.hostId
        let sourceWorkspaceId = source.workspaceId
        let targetWorkspaceId = target.workspaceId
        presentConfirmationAlert(alert) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.store?.mergeWorkspaces(
                    hostId: hostId,
                    sourceWorkspaceId: sourceWorkspaceId,
                    targetWorkspaceId: targetWorkspaceId
                )
            }
        }
    }

    func resolveWorkspaceConflict(model: OrbitSidebarWorkspaceHeaderModel) {
        store?.resolveWorkspaceConflict(hostId: model.hostId, workspaceId: model.workspaceId)
    }

    func ungroupWorkspace(model: OrbitSidebarWorkspaceHeaderModel) {
        store?.archiveWorkspace(
            hostId: model.hostId,
            workspaceId: model.workspaceId,
            keepAgentsUnclassified: true
        )
    }

    func confirmArchiveWorkspace(model: OrbitSidebarWorkspaceHeaderModel) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = OrbitL10n.fmt("Archive workspace \"%@\"?", model.title)
        if model.runningMemberCount > 0 {
            alert.informativeText = OrbitL10n.fmt(
                "%d conversation(s) (%d running) will be archived with this workspace. Files on disk will not be modified.",
                model.activeMemberCount,
                model.runningMemberCount
            )
        } else if model.activeMemberCount > 0 {
            alert.informativeText = OrbitL10n.fmt(
                "%d conversation(s) will be archived with this workspace. Files on disk will not be modified.",
                model.activeMemberCount
            )
        } else {
            alert.informativeText = OrbitL10n.tr("This empty workspace will be archived.")
        }
        let archiveBtn = alert.addButton(withTitle: OrbitL10n.tr("Archive Workspace"))
        archiveBtn.hasDestructiveAction = true
        alert.addButton(withTitle: OrbitL10n.tr("Cancel"))
        let hostId = model.hostId
        let workspaceId = model.workspaceId
        presentConfirmationAlert(alert) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.store?.archiveWorkspace(
                    hostId: hostId,
                    workspaceId: workspaceId,
                    keepAgentsUnclassified: false
                )
            }
        }
    }
}
