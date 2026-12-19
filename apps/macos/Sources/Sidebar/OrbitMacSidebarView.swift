import AppKit
import SwiftUI

// MARK: - Raycast Agents + Apple HIG Native Multi-Host macOS Sidebar
// Hosted inside AppKit `NSSplitViewItem(sidebarWithViewController:)` so macOS 14/15 vibrancy
// and macOS 26/27 Liquid Glass apply automatically with zero manual NSVisualEffectView hacks.

/// Canonical native macOS SF Symbols for top-level sidebar navigation rows.
enum OrbitMacSidebarNavIcon {
    static let newConversation = "plus"
    static let automations = "clock"
    static let personalAgent = "sparkles"
}

// MARK: - Shared Token-Tracked 60s Relative Clock (Leaf-Only Subscriptions + Wake Refresh)

/// Shared 60-second clock subscribed ONLY by leaf `OrbitSidebarRelativeTimeText` views that are
/// actually mounted on screen. Tracks active views by unique `UUID` inside `.task` (immune to
/// unbalanced `onAppear`/`onDisappear` inside `LazyVStack`) and refreshes immediately on Mac wake.
@MainActor
@Observable
final class OrbitSidebarRelativeClock {
    static let shared = OrbitSidebarRelativeClock()

    var nowEpochSec: TimeInterval = Date().timeIntervalSince1970

    @ObservationIgnored private var subscriberIds: Set<UUID> = []
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?

    func register(_ id: UUID) {
        let wasEmpty = subscriberIds.isEmpty
        subscriberIds.insert(id)
        if wasEmpty {
            nowEpochSec = Date().timeIntervalSince1970
            startObserving()
        }
    }

    func unregister(_ id: UUID) {
        guard subscriberIds.remove(id) != nil else { return }
        if subscriberIds.isEmpty {
            stopObserving()
        }
    }

    private func startObserving() {
        stopObserving()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.subscriberIds.isEmpty else { return }
                self.nowEpochSec = Date().timeIntervalSince1970
            }
        }
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    return
                }
                guard let self, !self.subscriberIds.isEmpty else { return }
                self.nowEpochSec = Date().timeIntervalSince1970
            }
        }
    }

    private func stopObserving() {
        timerTask?.cancel()
        timerTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }
}

private struct OrbitSidebarRelativeTimeText: View {
    let epochSec: TimeInterval
    var fontSize: CGFloat = 11

    @Environment(\.orbitPalette) private var palette
    private let clock = OrbitSidebarRelativeClock.shared

    var body: some View {
        let label = OrbitMacSidebarPresentation.formatCompactRelativeTime(
            epochSec: epochSec,
            nowEpochSec: clock.nowEpochSec
        )
        Text(label)
            .font(.system(size: fontSize))
            .monospacedDigit()
            .foregroundStyle(palette.fgFaint)
            .task {
                let id = UUID()
                clock.register(id)
                defer { clock.unregister(id) }
                let stream = AsyncStream<Void> { continuation in
                    continuation.onTermination = { _ in
                        Task { @MainActor in
                            OrbitSidebarRelativeClock.shared.unregister(id)
                        }
                    }
                }
                for await _ in stream {}
            }
    }
}

// MARK: - Zero-Shift AppKit Inline Rename Field & Native NSSearchField Filter Bar

/// Native AppKit `NSTextField` bridge matching sidebar row typography/insets with zero vertical
/// layout shift, auto-focus + select-all, CJK IME composition safety, Enter/blur commit, and Esc cancel.
private struct OrbitMacInlineRenameField: NSViewRepresentable {
    let initialText: String
    let placeholder: String
    let fontSize: CGFloat
    let fontWeight: NSFont.Weight
    let textColor: NSColor
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.stringValue = initialText
        field.placeholderString = placeholder
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        field.textColor = textColor
        context.coordinator.field = field
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        field.textColor = textColor
        field.placeholderString = placeholder
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OrbitMacInlineRenameField
        weak var field: NSTextField?
        private var didFinish: Bool = false

        init(parent: OrbitMacInlineRenameField) {
            self.parent = parent
        }

        private func finishCommit() {
            guard !didFinish else { return }
            didFinish = true
            let value = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if value.isEmpty {
                parent.onCancel()
            } else {
                parent.onCommit(value)
            }
        }

        private func finishCancel() {
            guard !didFinish else { return }
            didFinish = true
            parent.onCancel()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                finishCommit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                finishCancel()
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            finishCommit()
        }
    }
}

/// Native AppKit `NSSearchField` bridge for the collapsible sidebar inline filter bar (`⌘⇧F`),
/// intercepting `↑`/`↓`/`↵`/`Esc` cleanly with CJK IME composition safety and nonce-based auto-focus.
private struct OrbitMacSidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusNonce: UInt64
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: (_ openInSplit: Bool) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.controlSize = .small
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.placeholderString = placeholder
        field.stringValue = text
        if let cell = field.cell as? NSSearchFieldCell {
            cell.searchButtonCell = nil
            cell.cancelButtonCell = nil
        }
        context.coordinator.field = field
        context.coordinator.lastFocusNonce = focusNonce
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: OrbitMacSidebarSearchField
        weak var field: NSSearchField?
        var lastFocusNonce: UInt64 = 0

        init(parent: OrbitMacSidebarSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onMoveUp()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onMoveDown()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let openSplit = NSApp.currentEvent?.modifierFlags.contains(.command) == true
                parent.onSubmit(openSplit)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

// MARK: - Reference-Typed Action Router, On-Demand AppKit Row Menu & Structural Cache

/// Reference-typed action router passed to `Equatable` sidebar leaf rows so leaf views hold zero
/// closure props and subscribe to zero `@Observable` store properties (clicking a conversation
/// re-evaluates ONLY the 2 changed rows instead of the entire sidebar).
@MainActor
final class OrbitMacSidebarActionRouter {
    weak var store: OrbitMacAppStore?
    weak var preferences: OrbitMacWindowPreferences?
    var structuralIndex: OrbitMacSidebarStructuralIndex?
    var onNewSession: (_ hostId: String?, _ cwd: String?) -> Void = { _, _ in }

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

    // MARK: Selection & Navigation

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
        store.selectSession(hostId: hostId, agentId: agentId)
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

    // MARK: Conversation Mutations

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

    func commitInlineRenameConversation(hostId: String, agentId: String, newTitle: String) {
        store?.ui.inlineRenameTarget = nil
        store?.renameConversation(hostId: hostId, agentId: agentId, newTitle: newTitle)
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
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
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
        guard let projectId, let project = structuralIndex?.projectById[projectId] else {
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
        if alert.runModal() == .alertFirstButtonReturn {
            store?.deleteConversationPermanently(hostId: model.hostId, agentId: model.agentId)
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

    func commitInlineRenameProject(projectId: String, newName: String) {
        store?.ui.inlineRenameTarget = nil
        guard let project = structuralIndex?.projectById[projectId] else { return }
        store?.renameProject(project, newName: newName)
    }

    func organizeProjectWorkspaces(model: OrbitSidebarProjectHeaderModel) {
        store?.organizeProjectWorkspaces(
            hostId: model.hostId,
            projectRoot: model.primaryCwd,
            agentIds: model.unclassifiedAgentIds,
            autoApply: true
        )
    }

    func preferredExternalEditorKind() -> FfiExternalEditorKind {
        let raw = preferences?.preferredExternalEditor
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "zed": return .zed
        case "vscode", "code", "vs_code": return .vsCode
        case "terminal": return .terminal
        default: return .cursor
        }
    }

    func openInExternalEditor(
        editor: FfiExternalEditorKind? = nil,
        cwd: String,
        isLocalHost: Bool,
        sshAlias: String?
    ) {
        guard let store else { return }
        guard let desktop = store.session?.desktop else {
            store.showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        let chosen = editor ?? preferredExternalEditorKind()
        let sshTarget: String? = isLocalHost ? nil : sshAlias
        Task { @MainActor [weak store] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.openInEditor(editor: chosen, cwd: cwd, sshTarget: sshTarget)
                }
            } catch {
                store?.lastActionError = error.localizedDescription
                store?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    func revealInFinder(path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        if NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded) {
            return
        }
        openInExternalEditor(editor: .fileManager, cwd: path, isLocalHost: true, sshAlias: nil)
    }

    func confirmRemoveOrHideProject(model: OrbitSidebarProjectHeaderModel) {
        guard let project = structuralIndex?.projectById[model.projectId] else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = OrbitL10n.fmt("Remove project \"%@\"?", model.name)
        let summary: String
        if model.runningConversationCount > 0 {
            summary = OrbitL10n.fmt(
                "%d active conversation(s), %d currently running. Files on disk will not be modified.",
                model.activeConversationCount,
                model.runningConversationCount
            )
        } else if model.activeConversationCount > 0 {
            summary = OrbitL10n.fmt(
                "%d active conversation(s). Files on disk will not be modified.",
                model.activeConversationCount
            )
        } else {
            summary = OrbitL10n.tr("Files on disk will not be modified.")
        }
        alert.informativeText = summary
        alert.addButton(withTitle: OrbitL10n.tr("Remove Project Only"))
        let archiveBtn = alert.addButton(withTitle: OrbitL10n.tr("Remove & Archive Conversations"))
        archiveBtn.hasDestructiveAction = true
        alert.addButton(withTitle: OrbitL10n.tr("Cancel"))

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            store?.hideOrDeleteProject(project, archiveConversations: false)
        case .alertSecondButtonReturn:
            store?.hideOrDeleteProject(project, archiveConversations: true)
        default:
            break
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

    func commitInlineRenameWorkspace(hostId: String, workspaceId: String, newTitle: String) {
        store?.ui.inlineRenameTarget = nil
        store?.renameWorkspace(hostId: hostId, workspaceId: workspaceId, title: newTitle)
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
        if alert.runModal() == .alertFirstButtonReturn {
            store?.mergeWorkspaces(
                hostId: source.hostId,
                sourceWorkspaceId: source.workspaceId,
                targetWorkspaceId: target.workspaceId
            )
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
        if alert.runModal() == .alertFirstButtonReturn {
            store?.archiveWorkspace(
                hostId: model.hostId,
                workspaceId: model.workspaceId,
                keepAgentsUnclassified: false
            )
        }
    }

    // MARK: Drag & Drop Coordinators

    private static func resolveLinearDropPosition(
        orderedIds: [String],
        sourceId: String,
        targetId: String
    ) -> OrbitLinearDropPosition {
        guard let srcIdx = orderedIds.firstIndex(of: sourceId),
              let dstIdx = orderedIds.firstIndex(of: targetId) else {
            return .before
        }
        return srcIdx < dstIdx ? .after : .before
    }

    private static func applyLinearReorder(
        orderedIds: [String],
        sourceId: String,
        targetId: String
    ) -> [String]? {
        let position = resolveLinearDropPosition(
            orderedIds: orderedIds,
            sourceId: sourceId,
            targetId: targetId
        )
        guard !OrbitSidebarFilterLogic.isNoOpLinearDrop(
            orderedIds: orderedIds,
            sourceId: sourceId,
            targetId: targetId,
            position: position
        ) else {
            return nil
        }
        var reordered = orderedIds.filter { $0 != sourceId }
        guard let targetIdx = reordered.firstIndex(of: targetId) else {
            return nil
        }
        let insertIdx = position == .after ? (targetIdx + 1) : targetIdx
        reordered.insert(sourceId, at: insertIdx)
        return reordered == orderedIds ? nil : reordered
    }

    @discardableResult
    func handleDrop(wireStrings: [String], ontoConversation target: OrbitSidebarConversationRowModel) -> Bool {
        guard let store,
              let first = wireStrings.first,
              let payload = OrbitSidebarDragPayload.decode(from: first) else {
            return false
        }
        switch payload {
        case let .pinnedConversation(sourceThreadKey, _, _):
            guard target.sectionKind == .pinned, sourceThreadKey != target.threadKey else { return false }
            let currentOrder = structuralIndex?.pinnedItems.map(\.threadKey) ?? []
            guard let reordered = Self.applyLinearReorder(
                orderedIds: currentOrder,
                sourceId: sourceThreadKey,
                targetId: target.threadKey
            ) else { return false }
            store.reorderPinnedConversations(reordered)
            return true

        case let .conversation(sourceThreadKey, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, sourceScopeKey):
            guard sourceThreadKey != target.threadKey,
                  sourceHostId == target.hostId,
                  sourceProjectId == target.projectId else {
                return false
            }
            // Cross-scope drop (into target workspace OR out of workspace into unclassified list)
            if sourceScopeKey != target.scopeKey {
                if target.sectionKind == .workspace, let targetWsId = target.workspaceId {
                    store.moveConversationToWorkspace(
                        hostId: sourceHostId,
                        agentId: sourceAgentId,
                        targetWorkspaceId: targetWsId,
                        makeUnclassified: false
                    )
                    return true
                }
                if target.sectionKind == .unclassified, sourceWsId != nil {
                    store.moveConversationToWorkspace(
                        hostId: sourceHostId,
                        agentId: sourceAgentId,
                        targetWorkspaceId: nil,
                        makeUnclassified: true
                    )
                    return true
                }
                return false
            }
            // Same-scope vertical manual reorder
            let currentIds = currentAgentIds(inScopeKey: target.scopeKey, projectId: target.projectId, workspaceId: target.workspaceId)
            guard let reordered = Self.applyLinearReorder(
                orderedIds: currentIds,
                sourceId: sourceAgentId,
                targetId: target.agentId
            ) else { return false }
            let merged = OrbitSidebarFilterLogic.mergeSubsetOrder(
                previousOrder: store.sidebarPrefs.threadManualOrder[target.scopeKey],
                visibleOrderedIds: reordered
            )
            store.reorderScopeThreads(scopeKey: target.scopeKey, orderedAgentIds: merged)
            return true

        case .project:
            return false
        }
    }

    @discardableResult
    func handleDrop(wireStrings: [String], ontoWorkspace target: OrbitSidebarWorkspaceHeaderModel) -> Bool {
        guard let store,
              let first = wireStrings.first,
              let payload = OrbitSidebarDragPayload.decode(from: first) else {
            return false
        }
        guard case let .conversation(_, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, _) = payload else {
            return false
        }
        guard sourceHostId == target.hostId,
              sourceProjectId == target.projectId,
              sourceWsId != target.workspaceId else {
            return false
        }
        store.moveConversationToWorkspace(
            hostId: sourceHostId,
            agentId: sourceAgentId,
            targetWorkspaceId: target.workspaceId,
            makeUnclassified: false
        )
        return true
    }

    @discardableResult
    func handleDrop(wireStrings: [String], ontoProject target: OrbitSidebarProjectHeaderModel) -> Bool {
        guard let store,
              let first = wireStrings.first,
              let payload = OrbitSidebarDragPayload.decode(from: first) else {
            return false
        }
        switch payload {
        case let .project(sourceProjectId, _, sourceOrderKey):
            guard sourceProjectId != target.projectId, let index = structuralIndex else { return false }
            let currentOrder = index.projects.map { parsed -> String in
                let p = parsed.project
                return p.sortOrderKey.isEmpty ? p.id : p.sortOrderKey
            }
            guard let reordered = Self.applyLinearReorder(
                orderedIds: currentOrder,
                sourceId: sourceOrderKey,
                targetId: target.sortOrderKey
            ) else { return false }
            store.reorderProjects(reordered)
            return true

        case let .conversation(_, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, _):
            guard sourceHostId == target.hostId,
                  sourceProjectId == target.projectId,
                  sourceWsId != nil else {
                return false
            }
            store.moveConversationToWorkspace(
                hostId: sourceHostId,
                agentId: sourceAgentId,
                targetWorkspaceId: nil,
                makeUnclassified: true
            )
            return true

        case .pinnedConversation:
            return false
        }
    }

    private func currentAgentIds(inScopeKey scopeKey: String, projectId: String?, workspaceId: String?) -> [String] {
        guard let projectId,
              let parsedProj = structuralIndex?.projects.first(where: { $0.project.id == projectId }) else {
            return []
        }
        let rawIds: [String]
        if let workspaceId,
           let parsedWs = parsedProj.curatedWorkspaces.first(where: { $0.workspace.workspaceId == workspaceId }) {
            rawIds = parsedWs.visibleMembers.map(\.item.agent.agentId)
        } else {
            rawIds = parsedProj.unclassified.map(\.item.agent.agentId)
        }
        return OrbitMacSidebarPresentation.applyManualOrder(
            rawIds,
            orderedIds: store?.sidebarPrefs.threadManualOrder[scopeKey],
            idOf: { $0 }
        )
    }
}

/// On-demand native AppKit `NSMenu` presenter for sidebar row `⋯` buttons (Conversation / Project / Workspace).
/// Keeps zero idle `NSMenu`s on non-hovered rows while decoupling popup tracking completely from
/// SwiftUI `isHovered` so moving the pointer onto a menu item never unmounts/drops the action.
@MainActor
private final class OrbitMacSidebarNativeMenuController: NSObject {
    static let shared = OrbitMacSidebarNativeMenuController()

    private final class MenuActionBox: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }
    }

    func presentProjectMenu(model: OrbitSidebarProjectHeaderModel, router: OrbitMacSidebarActionRouter) {
        let menu = NSMenu(title: model.name)
        menu.autoenablesItems = false

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("New Conversation"),
                symbol: "plus",
                action: { router.startNewSession(hostId: model.hostId, cwd: model.primaryCwd) }
            )
        )
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("New Mission Workspace…"),
                symbol: "square.stack.3d.up",
                action: {
                    router.beginInlineCreateGroup(
                        projectId: model.projectId,
                        hostId: model.hostId,
                        projectRoot: model.primaryCwd
                    )
                }
            )
        )
        let organizeItem = makeItem(
            title: model.isOrganizing ? OrbitL10n.tr("Organizing…") : OrbitL10n.tr("AI Organize Workspaces"),
            symbol: "wand.and.stars",
            action: { router.organizeProjectWorkspaces(model: model) }
        )
        organizeItem.isEnabled = !model.isOrganizing && model.unclassifiedAgentIds.count >= 2
        menu.addItem(organizeItem)

        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Rename Project"),
                symbol: "pencil",
                action: { router.beginInlineRenameProject(model: model) }
            )
        )
        menu.addItem(
            makeSubmenuItem(
                title: OrbitL10n.tr("Open in External Editor"),
                symbol: "macwindow",
                submenu: makeExternalEditorSubmenu(
                    cwd: model.primaryCwd,
                    isLocalHost: model.isLocalHost,
                    sshAlias: model.sshAlias,
                    router: router
                )
            )
        )
        if model.isLocalHost {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Reveal in Finder"),
                    symbol: "folder",
                    action: { router.revealInFinder(path: model.primaryCwd) }
                )
            )
        }
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Path"),
                symbol: "doc.on.doc",
                action: { router.copyText(model.primaryCwd, toastMessage: OrbitL10n.tr("Copied project path")) }
            )
        )
        if model.isHostDisconnected {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Reconnect"),
                    symbol: "arrow.clockwise",
                    action: { router.reconnectHost(model.hostId) }
                )
            )
        }

        menu.addItem(.separator())
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Remove / Hide Project…"),
                symbol: "trash",
                action: { router.confirmRemoveOrHideProject(model: model) }
            )
        )

        popUpAtCurrentEvent(menu)
    }

    func presentWorkspaceMenu(model: OrbitSidebarWorkspaceHeaderModel, router: OrbitMacSidebarActionRouter) {
        let menu = NSMenu(title: model.title)
        menu.autoenablesItems = false

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("New Peer Conversation"),
                symbol: "plus",
                action: { router.spawnWorkspacePeer(model: model) }
            )
        )
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Open Mission Board"),
                symbol: "rectangle.3.group",
                action: { router.openWorkspaceMissionBoard(model) }
            )
        )
        menu.addItem(
            makeItem(
                title: model.isCollapsed
                    ? OrbitL10n.tr("Expand in Sidebar")
                    : OrbitL10n.tr("Collapse in Sidebar"),
                symbol: model.isCollapsed ? "chevron.down" : "chevron.right",
                action: { router.toggleWorkspaceExpanded(model) }
            )
        )

        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Rename Workspace"),
                symbol: "pencil",
                action: { router.beginInlineRenameWorkspace(model: model) }
            )
        )

        let siblings = router.siblingCuratedWorkspaces(for: model)
        if !siblings.isEmpty {
            let mergeSub = NSMenu(title: OrbitL10n.tr("Merge Into…"))
            mergeSub.autoenablesItems = false
            for target in siblings {
                mergeSub.addItem(
                    makeItem(
                        title: target.title,
                        symbol: "square.stack.3d.up",
                        action: { router.confirmMergeWorkspace(source: model, target: target) }
                    )
                )
            }
            menu.addItem(
                makeSubmenuItem(
                    title: OrbitL10n.tr("Merge Into…"),
                    symbol: "arrow.merge",
                    submenu: mergeSub
                )
            )
        }

        if model.hasConflict {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Resolve Conflict"),
                    symbol: "checkmark.shield",
                    action: { router.resolveWorkspaceConflict(model: model) }
                )
            )
        }

        if let primaryAgentId = model.primaryAgentId, (model.isWorktree || model.isProjectGitRepo) {
            let direction: FfiWorktreeHandoffDirection = model.isWorktree ? .worktreeToLocal : .localToWorktree
            menu.addItem(
                makeItem(
                    title: model.isWorktree
                        ? OrbitL10n.tr("Apply to Local…")
                        : OrbitL10n.tr("Move to Worktree…"),
                    symbol: "arrow.left.arrow.right",
                    action: {
                        router.openWorktreeHandoff(
                            hostId: model.hostId,
                            agentId: primaryAgentId,
                            direction: direction
                        )
                    }
                )
            )
        }

        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Worktree Path"),
                symbol: "doc.on.doc",
                action: { router.copyText(model.cwd, toastMessage: OrbitL10n.tr("Copied workspace path")) }
            )
        )
        menu.addItem(
            makeSubmenuItem(
                title: OrbitL10n.tr("Open in External Editor"),
                symbol: "macwindow",
                submenu: makeExternalEditorSubmenu(
                    cwd: model.cwd,
                    isLocalHost: model.isLocalHost,
                    sshAlias: model.sshAlias,
                    router: router
                )
            )
        )

        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Ungroup Conversations"),
                symbol: "folder.badge.minus",
                action: { router.ungroupWorkspace(model: model) }
            )
        )
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Archive Workspace…"),
                symbol: "archivebox",
                action: { router.confirmArchiveWorkspace(model: model) }
            )
        )

        popUpAtCurrentEvent(menu)
    }

    func presentConversationMenu(model: OrbitSidebarConversationRowModel, router: OrbitMacSidebarActionRouter) {
        let menu = NSMenu(title: model.title)
        menu.autoenablesItems = false

        // 1. Open in Peer Split
        if router.canOpenInPeerSplit(hostId: model.hostId, agentId: model.agentId) {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Open in Peer Split"),
                    symbol: "rectangle.split.2x1",
                    action: { router.openInPeerSplit(hostId: model.hostId, agentId: model.agentId, title: model.title) }
                )
            )
        }
        // 2. Pin / Unpin
        menu.addItem(
            makeItem(
                title: model.isPinned ? OrbitL10n.tr("Unpin") : OrbitL10n.tr("Pin"),
                symbol: model.isPinned ? "pin.slash" : "pin",
                action: { router.setPinned(hostId: model.hostId, agentId: model.agentId, pinned: !model.isPinned) }
            )
        )
        // 3. Mark Read / Unread (suppressed while actively foreground-running)
        if !model.isForegroundRunning {
            menu.addItem(
                makeItem(
                    title: model.isUnread ? OrbitL10n.tr("Mark Read") : OrbitL10n.tr("Mark Unread"),
                    symbol: model.isUnread ? "checkmark.circle" : "envelope.badge",
                    action: { router.setUnread(hostId: model.hostId, agentId: model.agentId, unread: !model.isUnread) }
                )
            )
        }
        // 4. Rename (inline)
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Rename"),
                symbol: "pencil",
                action: { router.beginInlineRenameConversation(model: model) }
            )
        )

        menu.addItem(.separator())

        // 5. Fork Conversation
        if model.isProjectGitRepo {
            let forkSub = NSMenu(title: OrbitL10n.tr("Fork Conversation"))
            forkSub.autoenablesItems = false
            forkSub.addItem(
                makeItem(
                    title: OrbitL10n.tr("Fork Here"),
                    symbol: "arrow.triangle.branch",
                    action: { router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: false) }
                )
            )
            forkSub.addItem(
                makeItem(
                    title: OrbitL10n.tr("Fork in New Worktree"),
                    symbol: "plus.square.on.square",
                    action: { router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: true) }
                )
            )
            menu.addItem(
                makeSubmenuItem(
                    title: OrbitL10n.tr("Fork Conversation"),
                    symbol: "arrow.triangle.branch",
                    submenu: forkSub
                )
            )
        } else {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Fork Conversation"),
                    symbol: "arrow.triangle.branch",
                    action: { router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: false) }
                )
            )
        }

        // 6. Move to Group submenu
        let projectWorkspaces = router.curatedWorkspaces(forProjectId: model.projectId)
        let isInCuratedGroup = projectWorkspaces.contains { $0.workspaceId == model.workspaceId }
        let moveSub = NSMenu(title: OrbitL10n.tr("Move to Group"))
        moveSub.autoenablesItems = false
        for ws in projectWorkspaces where ws.workspaceId != model.workspaceId {
            moveSub.addItem(
                makeItem(
                    title: ws.title,
                    symbol: "square.stack.3d.up",
                    action: {
                        router.moveConversationToWorkspace(
                            hostId: model.hostId,
                            agentId: model.agentId,
                            targetWorkspaceId: ws.workspaceId
                        )
                    }
                )
            )
        }
        if let projectId = model.projectId,
           let project = router.structuralIndex?.projectById[projectId] {
            if !moveSub.items.isEmpty {
                moveSub.addItem(.separator())
            }
            moveSub.addItem(
                makeItem(
                    title: OrbitL10n.tr("New Group…"),
                    symbol: "plus",
                    action: {
                        router.beginInlineCreateGroup(
                            projectId: project.id,
                            hostId: project.hostId,
                            projectRoot: project.primaryCwd,
                            moveAgentId: model.agentId
                        )
                    }
                )
            )
        }
        if isInCuratedGroup {
            moveSub.addItem(.separator())
            moveSub.addItem(
                makeItem(
                    title: OrbitL10n.tr("Remove from Group"),
                    symbol: "folder.badge.minus",
                    action: {
                        router.moveConversationToWorkspace(
                            hostId: model.hostId,
                            agentId: model.agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true
                        )
                    }
                )
            )
        }
        if !moveSub.items.isEmpty {
            menu.addItem(
                makeSubmenuItem(
                    title: OrbitL10n.tr("Move to Group"),
                    symbol: "square.stack.3d.up",
                    submenu: moveSub
                )
            )
        }

        // 10. Worktree Handoff (when worktree / git repo)
        if model.isWorktree || model.isProjectGitRepo {
            let direction: FfiWorktreeHandoffDirection = model.isWorktree ? .worktreeToLocal : .localToWorktree
            menu.addItem(
                makeItem(
                    title: model.isWorktree
                        ? OrbitL10n.tr("Worktree Handoff (Apply to Local)…")
                        : OrbitL10n.tr("Worktree Handoff (Move to Worktree)…"),
                    symbol: "arrow.left.arrow.right",
                    action: {
                        router.openWorktreeHandoff(
                            hostId: model.hostId,
                            agentId: model.agentId,
                            direction: direction
                        )
                    }
                )
            )
        }

        menu.addItem(.separator())

        // 7. Summarize
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Summarize"),
                symbol: "doc.text",
                action: { router.summarizeConversation(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        // 8. Export Transcript…
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Export Transcript…"),
                symbol: "square.and.arrow.up",
                action: { router.openExportTranscript(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        // 9. Copy Code Blocks…
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Code Blocks…"),
                symbol: "chevron.left.forwardslash.chevron.right",
                action: { router.openCopyCodeBlocks(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        // 11. Copy Session ID
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Session ID"),
                symbol: "doc.on.doc",
                action: { router.copyText(model.agentId, toastMessage: OrbitL10n.tr("Copied session ID")) }
            )
        )

        menu.addItem(.separator())

        // 12. Detach Runtime
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Detach Runtime"),
                symbol: "bolt.slash",
                action: { router.detachConversation(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        // 13. Reclaim Conversation
        let reclaimItem = makeItem(
            title: OrbitL10n.tr("Reclaim Conversation"),
            symbol: "tray.and.arrow.down",
            action: { router.reclaimConversation(hostId: model.hostId, agentId: model.agentId) }
        )
        reclaimItem.isEnabled = !model.isForegroundRunning
        menu.addItem(reclaimItem)

        menu.addItem(.separator())

        // 14. Archive (⌘⌫ / Undoable)
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Archive"),
                symbol: "archivebox",
                action: { router.archiveConversation(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        // 15. Delete Permanently (NSAlert confirmation)
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Delete Permanently…"),
                symbol: "trash",
                action: { router.confirmDeleteConversation(model: model) }
            )
        )

        popUpAtCurrentEvent(menu)
    }

    private func makeExternalEditorSubmenu(
        cwd: String,
        isLocalHost: Bool,
        sshAlias: String?,
        router: OrbitMacSidebarActionRouter
    ) -> NSMenu {
        let sub = NSMenu(title: OrbitL10n.tr("Open in External Editor"))
        sub.autoenablesItems = false
        let entries: [(String, FfiExternalEditorKind, String)] = [
            ("Cursor", .cursor, "macwindow"),
            ("VS Code", .vsCode, "chevron.left.forwardslash.chevron.right"),
            ("Zed", .zed, "bolt"),
            (OrbitL10n.tr("Terminal"), .terminal, "terminal"),
        ]
        for (label, kind, symbol) in entries {
            sub.addItem(
                makeItem(
                    title: label,
                    symbol: symbol,
                    action: {
                        router.openInExternalEditor(
                            editor: kind,
                            cwd: cwd,
                            isLocalHost: isLocalHost,
                            sshAlias: sshAlias
                        )
                    }
                )
            )
        }
        return sub
    }

    private func makeItem(title: String, symbol: String, action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.representedObject = MenuActionBox(action)
        return item
    }

    private func makeSubmenuItem(title: String, symbol: String, submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.submenu = submenu
        return item
    }

    private func popUpAtCurrentEvent(_ menu: NSMenu) {
        if let event = NSApp.currentEvent,
           [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp].contains(event.type),
           let window = event.window,
           let contentView = window.contentView {
            let pt = contentView.convert(event.locationInWindow, from: nil)
            let yOffset: CGFloat = contentView.isFlipped ? 10 : -10
            menu.popUp(positioning: nil, at: NSPoint(x: pt.x - 4, y: pt.y + yOffset), in: contentView)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? MenuActionBox else { return }
        box.handler()
    }
}

/// Non-observable memoization holder keyed on O(1) monotonic snapshot versions (`sidebarSnapshotVersion`
/// and `hostsVersion`), so same-revision sidebar search/filter/read updates invalidate immediately while
/// selection/collapse/hover transitions reuse the parsed structural index with zero O(N) work.
@MainActor
private final class OrbitMacSidebarIndexCache {
    private var cached: OrbitMacSidebarStructuralIndex?
    private var cachedSidebarVersion: UInt64 = .max
    private var cachedHostsVersion: UInt64 = .max

    func resolve(
        sidebar: FfiFleetSidebar?,
        sidebarSnapshotVersion: UInt64,
        hosts: [FfiHostCard],
        hostsVersion: UInt64
    ) -> OrbitMacSidebarStructuralIndex {
        if let cached,
           cachedSidebarVersion == sidebarSnapshotVersion,
           cachedHostsVersion == hostsVersion {
            return cached
        }
        let rebuilt = OrbitMacSidebarStructuralIndex(
            sidebar: sidebar,
            hosts: hosts
        )
        cached = rebuilt
        cachedSidebarVersion = sidebarSnapshotVersion
        cachedHostsVersion = hostsVersion
        return rebuilt
    }
}

// MARK: - Main Sidebar View (Single Flat Virtualized LazyVStack)

struct OrbitMacSidebarView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onNewSession: (_ hostId: String?, _ cwd: String?) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let nativeMetrics = OrbitMacNativeSidebarMetrics.shared
    @State private var indexCache = OrbitMacSidebarIndexCache()
    @State private var actionRouter = OrbitMacSidebarActionRouter()
    @State private var isPresentingAddProjectPanel: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sizing = nativeMetrics.sizing
        let sidebar = store.fleet.sidebar
        let hosts = store.fleet.hosts
        let structuralIndex = indexCache.resolve(
            sidebar: sidebar,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            hosts: hosts,
            hostsVersion: store.fleet.hostsVersion
        )
        let _ = actionRouter.bind(
            store: store,
            preferences: preferences,
            structuralIndex: structuralIndex,
            onNewSession: onNewSession
        )
        let hasFilterActive = store.fleet.filter == .activeUnread
        let activeFilterQuery = store.ui.isSidebarFilterOpen ? store.ui.sidebarFilterQuery : ""
        let flatRows = structuralIndex.buildFlatRows(
            selectedHostId: store.fleet.selectedHostId,
            selectedAgentId: store.fleet.selectedAgentId,
            activeCwd: store.activeCwd,
            isConversationMode: store.workspacePanel == .conversation,
            isDraftNewSession: store.isDraftNewSession,
            hasFilterActive: hasFilterActive,
            bootIsReady: store.bootState == .ready,
            isProjectCollapsed: { store.isProjectCollapsed($0) },
            collapsedWorkspaceIds: store.collapsedWorkspaceIds,
            expandedMoreProjectIds: store.expandedMoreProjectIds,
            isWorkspaceExpanded: { store.isWorkspaceExpandedInSidebar($0) },
            filterQuery: activeFilterQuery,
            nonEmptyDraftKeys: store.composer.nonEmptyDraftKeys,
            keyboardFocusedKey: store.ui.isSidebarFilterOpen ? store.ui.sidebarKeyboardFocusedKey : nil,
            hiddenProjectKeys: store.sidebarPrefs.hiddenProjectKeys,
            threadManualOrder: store.sidebarPrefs.threadManualOrder,
            sortMode: store.fleet.sort,
            organizeStatusByProjectKey: store.cachedOrganizeStatusByProjectKey,
            inlineCreateGroupTarget: store.ui.inlineCreateGroupTarget
        )
        let visibleNavItems = store.ui.isSidebarFilterOpen
            ? OrbitMacSidebarPresentation.visibleNavigationItems(from: flatRows)
            : []
        let archivedCount = store.cachedTotalArchivedCount

        VStack(spacing: 0) {
            // 1. Top Global Navigation: native macOS source-list rows tracking system Sidebar icon size
            VStack(spacing: sizing.rowSpacing) {
                OrbitMacSidebarNavRow(
                    title: OrbitL10n.tr("New Conversation"),
                    systemImage: OrbitMacSidebarNavIcon.newConversation,
                    shortcutHint: "⌘N",
                    isSelected: store.workspacePanel == .conversation && store.isDraftNewSession,
                    sizing: sizing,
                    action: { onNewSession(nil, nil) }
                )

                OrbitMacSidebarNavRow(
                    title: OrbitL10n.tr("Automations"),
                    systemImage: OrbitMacSidebarNavIcon.automations,
                    shortcutHint: nil,
                    isSelected: store.workspacePanel == .automations,
                    sizing: sizing,
                    action: { store.openAutomations() }
                )

                OrbitMacSidebarNavRow(
                    title: OrbitL10n.tr("Personal Agent"),
                    systemImage: OrbitMacSidebarNavIcon.personalAgent,
                    shortcutHint: "⇧⌘O",
                    badgeCount: store.personalAgentNeedsYouCount,
                    badgeTint: palette.warning,
                    isSelected: store.workspacePanel == .personalAgentOverview || store.isActiveSessionPersonalRouter,
                    sizing: sizing,
                    action: { store.openPersonalAgent() }
                )
            }
            .padding(.horizontal, sizing.horizontalOuterPadding)
            .padding(.top, 4)
            .padding(.bottom, 8)

            // 1b. Collapsible Native NSSearchField Inline Filter Bar (⌘⇧F)
            if store.ui.isSidebarFilterOpen {
                sidebarInlineFilterBar(
                    navItems: visibleNavItems,
                    sizing: sizing,
                    palette: palette
                )
                .padding(.horizontal, sizing.horizontalOuterPadding)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            OrbitMacNativeSidebarSeparator()

            // 2. Truly Virtualized Flat Mission-Control Body (Single LazyVStack — zero nested VStacks)
            ScrollViewReader { scrollProxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: sizing.rowSpacing) {
                        ForEach(flatRows) { row in
                            flatRowView(
                                row,
                                sizing: sizing,
                                structuralIndex: structuralIndex,
                                archivedCount: archivedCount,
                                palette: palette
                            )
                            .id(row.id)
                        }
                    }
                    .padding(.horizontal, sizing.horizontalOuterPadding)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                }
                .onChange(of: store.sidebarScrollToSelectedNonce, initial: true) { _, _ in
                    guard let scope = store.activeScope else { return }
                    let targetKey = OrbitMacSidebarPresentation.threadKey(hostId: scope.hostId, agentId: scope.agentId)
                    DispatchQueue.main.async {
                        scrollProxy.scrollTo(targetKey, anchor: .center)
                    }
                }
                .onChange(of: store.ui.sidebarKeyboardFocusedKey) { _, focusedKey in
                    guard let focusedKey, store.ui.isSidebarFilterOpen else { return }
                    DispatchQueue.main.async {
                        scrollProxy.scrollTo(focusedKey, anchor: .center)
                    }
                }
            }

            OrbitMacNativeSidebarSeparator()

            // 3. Pure Native macOS Sidebar Footer: Settings + Archived + Native Hosts Status Menu
            sidebarNativeFooter(palette: palette, sizing: sizing, archivedCount: archivedCount)
        }
        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: store.ui.isSidebarFilterOpen)
        .environment(\.orbitPalette, palette)
        .sheet(
            isPresented: Binding(
                get: { store.remoteFolderPickerHostId != nil },
                set: { open in
                    if !open { store.remoteFolderPickerHostId = nil }
                }
            )
        ) {
            if let hostId = store.remoteFolderPickerHostId,
               let host = structuralIndex.hostsById[hostId] {
                OrbitMacRemoteFolderPickerSheet(
                    store: store,
                    host: host,
                    onDismiss: { store.remoteFolderPickerHostId = nil }
                )
                .environment(\.orbitPalette, palette)
            }
        }
    }

    @ViewBuilder
    private func sidebarInlineFilterBar(
        navItems: [OrbitSidebarNavItem],
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        let trimmed = store.ui.sidebarFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            OrbitMacSidebarSearchField(
                text: Binding(
                    get: { store.ui.sidebarFilterQuery },
                    set: { next in
                        store.ui.sidebarFilterQuery = next
                        let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.isEmpty {
                            store.ui.sidebarKeyboardFocusedKey = nil
                        }
                    }
                ),
                placeholder: OrbitL10n.tr("Filter (@host:, @provider:)"),
                focusNonce: store.ui.sidebarFilterFocusNonce,
                onMoveUp: {
                    store.ui.sidebarKeyboardFocusedKey = OrbitMacSidebarPresentation.stepKeyboardFocusedKey(
                        currentKey: store.ui.sidebarKeyboardFocusedKey,
                        items: navItems,
                        delta: -1
                    )
                },
                onMoveDown: {
                    store.ui.sidebarKeyboardFocusedKey = OrbitMacSidebarPresentation.stepKeyboardFocusedKey(
                        currentKey: store.ui.sidebarKeyboardFocusedKey,
                        items: navItems,
                        delta: 1
                    )
                },
                onSubmit: { openInSplit in
                    let target: OrbitSidebarNavItem? = {
                        if let focused = store.ui.sidebarKeyboardFocusedKey,
                           let match = navItems.first(where: { $0.threadKey == focused }) {
                            return match
                        }
                        return navItems.first
                    }()
                    guard let target else { return }
                    if openInSplit && actionRouter.canOpenInPeerSplit(hostId: target.hostId, agentId: target.agentId) {
                        actionRouter.openInPeerSplit(hostId: target.hostId, agentId: target.agentId, title: target.title)
                    } else {
                        store.selectSession(hostId: target.hostId, agentId: target.agentId)
                    }
                    store.ui.isSidebarFilterOpen = false
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                },
                onCancel: {
                    if !store.ui.sidebarFilterQuery.isEmpty {
                        store.ui.sidebarFilterQuery = ""
                        store.ui.sidebarKeyboardFocusedKey = nil
                    } else {
                        store.ui.isSidebarFilterOpen = false
                        store.ui.sidebarKeyboardFocusedKey = nil
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 18)

            if !trimmed.isEmpty {
                Text("\(navItems.count)")
                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(navItems.isEmpty ? palette.warning : palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            }

            Button {
                if !store.ui.sidebarFilterQuery.isEmpty {
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                    store.ui.sidebarFilterFocusNonce &+= 1
                } else {
                    store.ui.isSidebarFilterOpen = false
                    store.ui.sidebarKeyboardFocusedKey = nil
                }
            } label: {
                Image(systemName: trimmed.isEmpty ? "xmark" : "xmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help(trimmed.isEmpty ? OrbitL10n.tr("Close filter (Esc)") : OrbitL10n.tr("Clear filter"))
        }
        .padding(.horizontal, 8)
        .frame(height: max(26, sizing.secondaryRowHeight))
        .background(
            RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                .fill(Color(nsColor: .tertiarySystemFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func flatRowView(
        _ row: OrbitSidebarFlatRow,
        sizing: OrbitMacNativeSidebarSizing,
        structuralIndex: OrbitMacSidebarStructuralIndex,
        archivedCount: Int,
        palette: OrbitPalette
    ) -> some View {
        switch row {
        case let .attentionHeader(count):
            Button {
                store.openPersonalAgent()
            } label: {
                sectionHeader(
                    OrbitL10n.tr("Needs Attention"),
                    count: count,
                    accent: palette.warning,
                    sizing: sizing,
                    palette: palette
                )
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))
            .help(OrbitL10n.tr("Open Personal Agent triage"))

        case let .pinnedHeader(count):
            sectionHeader(
                OrbitL10n.tr("Pinned"),
                count: count,
                accent: nil,
                sizing: sizing,
                palette: palette
            )
            .padding(.top, structuralIndex.attentionItems.isEmpty ? 0 : 12)

        case let .projectsHeader(projectCount, hasFilterActive, anyProjectExpanded):
            let hasLeadingSection = !structuralIndex.attentionItems.isEmpty || !structuralIndex.pinnedItems.isEmpty
            projectsSectionHeader(
                projectIds: structuralIndex.projects.map(\.project.id),
                projectCount: projectCount,
                hasFilterActive: hasFilterActive,
                anyProjectExpanded: anyProjectExpanded,
                archivedCount: archivedCount,
                sizing: sizing,
                palette: palette
            )
            .padding(.top, hasLeadingSection ? 12 : 0)

        case .filterBanner:
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Showing active & unread"))
                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                    .foregroundStyle(palette.accentSky)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(OrbitL10n.tr("Reset")) {
                    store.setSidebarFilter(.all)
                }
                .buttonStyle(.plain)
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.sectionHeaderHeight)

        case let .projectHeader(model):
            let isRenaming: Bool = {
                if case let .project(pid, _, _, _) = store.ui.inlineRenameTarget {
                    return pid == model.projectId
                }
                return false
            }()
            OrbitMacProjectHeaderRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .inlineCreateGroup(_, hostId, projectRoot, moveAgentId):
            OrbitMacInlineCreateGroupRow(
                hostId: hostId,
                projectRoot: projectRoot,
                moveAgentId: moveAgentId,
                sizing: sizing,
                router: actionRouter
            )

        case let .workspaceHeader(model):
            let isRenaming: Bool = {
                if case let .workspace(hid, wid, _) = store.ui.inlineRenameTarget {
                    return hid == model.hostId && wid == model.workspaceId
                }
                return false
            }()
            OrbitMacWorkspaceHeaderRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .workspaceEmptyHint(_, _, allMembersPromoted):
            HStack(spacing: 7) {
                Color.clear.frame(width: 16, height: 16)
                Text(
                    allMembersPromoted
                        ? OrbitL10n.tr("All conversations shown above")
                        : OrbitL10n.tr("Empty group")
                )
                .font(.system(size: sizing.secondaryFontSize))
                .foregroundStyle(palette.fgFaint)
                .lineLimit(1)
                Spacer()
            }
            .padding(.leading, sizing.horizontalInnerPadding + 14)
            .padding(.trailing, sizing.horizontalInnerPadding)
            .frame(height: sizing.secondaryRowHeight)

        case let .conversation(model):
            let isRenaming: Bool = {
                if case let .conversation(hid, aid, _) = store.ui.inlineRenameTarget {
                    return hid == model.hostId && aid == model.agentId
                }
                return false
            }()
            OrbitMacConversationRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case .projectEmptyFiltered:
            HStack(spacing: 7) {
                Color.clear
                    .frame(width: 16, height: 16)
                Text(OrbitL10n.tr("No active or unread conversations"))
                    .font(.system(size: sizing.secondaryFontSize))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.secondaryRowHeight)

        case let .projectEmptyAction(_, hostId, primaryCwd):
            Button {
                onNewSession(hostId, primaryCwd)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "plus")
                        .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                        .foregroundStyle(palette.fgMuted.opacity(0.8))
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.tr("New Conversation"))
                        .font(.system(size: sizing.titleFontSize))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.rowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.rowCornerRadius))

        case let .projectShowMore(projectId, hiddenCount):
            Button {
                actionRouter.setProjectShowMore(projectId, expanded: true)
            } label: {
                HStack(spacing: 7) {
                    Color.clear
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.fmt("Show more (%d remaining)", hiddenCount))
                        .font(.system(size: sizing.secondaryFontSize))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.secondaryRowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))

        case let .projectShowLess(projectId):
            Button {
                actionRouter.setProjectShowMore(projectId, expanded: false)
            } label: {
                HStack(spacing: 7) {
                    Color.clear
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.tr("Show less"))
                        .font(.system(size: sizing.secondaryFontSize))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.secondaryRowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))

        case let .emptyProjects(hasFilterActive):
            Text(
                hasFilterActive
                    ? OrbitL10n.tr("No active or unread conversations")
                    : OrbitL10n.tr("No projects yet")
            )
            .font(.system(size: sizing.secondaryFontSize))
            .foregroundStyle(palette.fgFaint)
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .padding(.vertical, 6)

        case .emptyFilterResults:
            HStack(spacing: 8) {
                Text(OrbitL10n.tr("No matching conversations"))
                    .font(.system(size: sizing.secondaryFontSize))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(OrbitL10n.tr("Reset")) {
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                    store.ui.sidebarFilterFocusNonce &+= 1
                }
                .buttonStyle(.plain)
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .foregroundStyle(palette.accentSky)
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func sectionHeader(
        _ title: String,
        count: Int,
        accent: Color?,
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(accent ?? palette.fgMuted)
            Text("\(count)")
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .monospacedDigit()
                .foregroundStyle((accent ?? palette.fgFaint).opacity(0.85))
            Spacer()
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.sectionHeaderHeight)
    }

    @ViewBuilder
    private func projectsSectionHeader(
        projectIds: [String],
        projectCount: Int,
        hasFilterActive: Bool,
        anyProjectExpanded: Bool,
        archivedCount: Int,
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 3) {
            Text(OrbitL10n.tr("Projects"))
                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)

            Spacer(minLength: 4)

            // 1. Inline Sidebar Filter Toggle (⌘⇧F)
            Button {
                if store.ui.isSidebarFilterOpen {
                    store.ui.isSidebarFilterOpen = false
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                } else {
                    store.ui.isSidebarFilterOpen = true
                    store.ui.sidebarFilterFocusNonce &+= 1
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(store.ui.isSidebarFilterOpen ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(isActive: store.ui.isSidebarFilterOpen, cornerRadius: 6))
            .help("\(OrbitL10n.tr("Filter sidebar")) (⇧⌘F)")

            // 2. Sort & Filter Menu (pure Apple HIG native NSMenu: Section headers + Toggle checkmarks)
            Menu {
                Section(OrbitL10n.tr("Sort by")) {
                    Toggle(
                        OrbitL10n.tr("Recent"),
                        isOn: Binding(
                            get: { store.fleet.sort == .recent },
                            set: { if $0 { store.setSidebarSort(.recent) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Name"),
                        isOn: Binding(
                            get: { store.fleet.sort == .alphabetical },
                            set: { if $0 { store.setSidebarSort(.alphabetical) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Custom"),
                        isOn: Binding(
                            get: { store.fleet.sort == .manual },
                            set: { if $0 { store.setSidebarSort(.manual) } }
                        )
                    )
                }

                Section(OrbitL10n.tr("Show")) {
                    Toggle(
                        OrbitL10n.tr("All"),
                        isOn: Binding(
                            get: { store.fleet.filter == .all },
                            set: { if $0 { store.setSidebarFilter(.all) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Active & unread"),
                        isOn: Binding(
                            get: { store.fleet.filter == .activeUnread },
                            set: { if $0 { store.setSidebarFilter(.activeUnread) } }
                        )
                    )
                }

                Section {
                    if projectCount > 1 {
                        Button(anyProjectExpanded ? OrbitL10n.tr("Collapse All") : OrbitL10n.tr("Expand All")) {
                            store.setAllProjectsCollapsed(projectIds, collapsed: anyProjectExpanded)
                        }
                    }

                    Button(
                        archivedCount > 0
                            ? OrbitL10n.fmt("Archived Conversations (%d)", archivedCount)
                            : OrbitL10n.tr("Archived Conversations")
                    ) {
                        store.ui.isArchivedSheetPresented = true
                    }
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hasFilterActive ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 22, height: 22)
                    if hasFilterActive {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5, height: 5)
                            .offset(x: -1, y: 2)
                    }
                }
                .orbitNativeSidebarMenuIconSurface(isActive: hasFilterActive, cornerRadius: 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Sort and filter projects"))

            // 3. Add Project Button (Local NSOpenPanel / Remote Folder Browser Sheet)
            addProjectControl(palette: palette)
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.actionHeaderHeight)
    }

    @ViewBuilder
    private func addProjectControl(palette: OrbitPalette) -> some View {
        let hosts = store.fleet.hosts
        if hosts.isEmpty {
            Button(action: onOpenSettings) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
            .help(OrbitL10n.tr("Add Project"))
        } else if hosts.count == 1, let onlyHost = hosts.first {
            Button {
                triggerAddProject(for: onlyHost)
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
            .help(OrbitL10n.tr("Add Project"))
        } else {
            Menu {
                Section(OrbitL10n.tr("Add Project")) {
                    ForEach(hosts, id: \.hostId) { host in
                        Button {
                            triggerAddProject(for: host)
                        } label: {
                            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                            let tag = host.isLocal
                                ? OrbitL10n.tr("Local")
                                : (host.sshAlias?.isEmpty == false ? "SSH" : (isOnline ? OrbitL10n.tr("Online") : OrbitL10n.tr("Offline")))
                            Label("\(host.displayName) · \(tag)", systemImage: host.isLocal ? "laptopcomputer" : "server.rack")
                        }
                    }
                }
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
                    .orbitNativeSidebarMenuIconSurface(isActive: false, cornerRadius: 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Add Project"))
        }
    }

    private func triggerAddProject(for host: FfiHostCard) {
        if host.isLocal {
            guard !isPresentingAddProjectPanel, store.session != nil else { return }
            isPresentingAddProjectPanel = true
            let candidateCwd = store.activeCwd
            let hostId = host.hostId
            Task { @MainActor in
                defer { isPresentingAddProjectPanel = false }
                // Resolve directory existence off-main so unresponsive/network volumes never stall UI.
                let directoryURL: URL? = await Task.detached(priority: .userInitiated) {
                    let trimmed = candidateCwd.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed != "~" else { return nil }
                    let expanded = (trimmed as NSString).expandingTildeInPath
                    let url = URL(fileURLWithPath: expanded, isDirectory: true)
                    var isDir: ObjCBool = false
                    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
                        ? url
                        : nil
                }.value

                guard store.session != nil else { return }
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.canCreateDirectories = true
                panel.prompt = OrbitL10n.tr("Add Project")
                panel.directoryURL = directoryURL
                if panel.runModal() == .OK, let selectedURL = panel.url, store.session != nil {
                    await store.addProjectDirectory(hostId: hostId, directory: selectedURL.path)
                }
            }
        } else {
            store.remoteFolderPickerHostId = host.hostId
        }
    }

    @ViewBuilder
    private func sidebarNativeFooter(
        palette: OrbitPalette,
        sizing: OrbitMacNativeSidebarSizing,
        archivedCount: Int
    ) -> some View {
        let hosts = store.fleet.hosts
        let phases: [OrbitHostConnectionPhase] = hosts.map { host in
            switch host.connectionState {
            case .onlineDirect: return .onlineDirect
            case .onlineRelay: return .onlineRelay
            case .connectingDirect: return .connectingDirect
            case .connectingRelay: return .connectingRelay
            case .disconnected: return .disconnected
            }
        }
        let health = OrbitFleetHealthLogic.summarize(phases: phases)
        let isUpdaterBusy: Bool = {
            switch store.updater.status {
            case .checking, .upgradingRemoteFleet: return true
            default: return false
            }
        }()
        let hasUpdateReady = store.updater.status == .readyToRelaunch

        HStack(spacing: 4) {
            OrbitMacSidebarNavRow(
                title: OrbitL10n.tr("Settings"),
                systemImage: "gearshape",
                shortcutHint: "⌘,",
                isSelected: false,
                showTrailingSpinner: isUpdaterBusy,
                showUpdateDot: hasUpdateReady,
                sizing: sizing,
                action: {
                    store.requestedSettingsSection = nil
                    onOpenSettings()
                }
            )

            // Dedicated Archived Conversations button with live cross-host count badge
            Button {
                store.ui.isArchivedSheetPresented = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "archivebox")
                        .font(.system(size: max(11.5, sizing.iconFontSize - 1.5), weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    if archivedCount > 0 {
                        Text("\(archivedCount)")
                            .font(.system(size: sizing.metaFontSize, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: sizing.rowHeight)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(isActive: store.ui.isArchivedSheetPresented, cornerRadius: sizing.rowCornerRadius))
            .fixedSize()
            .help(
                archivedCount > 0
                    ? OrbitL10n.fmt("Archived Conversations (%d)", archivedCount)
                    : OrbitL10n.tr("Archived Conversations")
            )
            .accessibilityLabel(OrbitL10n.tr("Archived Conversations"))
            .accessibilityValue(archivedCount > 0 ? "\(archivedCount)" : "")

            // Pure native macOS Hosts status Menu pill
            Menu {
                if hosts.isEmpty {
                    Text(
                        store.bootState == .ready
                            ? OrbitL10n.tr("No host connected")
                            : OrbitL10n.tr("Connecting…")
                    )
                } else {
                    Section(
                        OrbitL10n.fmt("%d of %d hosts online", health.online, health.total)
                    ) {
                        ForEach(hosts, id: \.hostId) { host in
                            let stateText: String = {
                                switch host.connectionState {
                                case .onlineDirect:
                                    return OrbitL10n.tr("Online (Direct)")
                                case .onlineRelay:
                                    return OrbitL10n.tr("Online (Relay)")
                                case .connectingDirect, .connectingRelay:
                                    return OrbitL10n.tr("Connecting")
                                case .disconnected:
                                    return OrbitL10n.tr("Offline")
                                }
                            }()
                            Button {
                                if host.connectionState == .disconnected {
                                    store.reconnectHost(hostId: host.hostId)
                                } else {
                                    store.requestedSettingsSection = .hosts
                                    onOpenSettings()
                                }
                            } label: {
                                Text("\(host.displayName) · \(stateText)")
                            }
                        }
                    }
                }

                Section {
                    Button(OrbitL10n.tr("Manage Hosts")) {
                        store.requestedSettingsSection = .hosts
                        onOpenSettings()
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    if hosts.isEmpty && store.bootState != .ready {
                        OrbitMacSidebarSpinner(size: 10.5)
                    } else if health.connecting > 0 {
                        OrbitMacSidebarSpinner(size: 10.5)
                    } else {
                        Circle()
                            .fill(
                                hosts.isEmpty
                                    ? Color(nsColor: .tertiaryLabelColor)
                                    : health.online == health.total
                                        ? palette.direct
                                        : health.online > 0
                                            ? palette.warning
                                            : Color(nsColor: .tertiaryLabelColor)
                            )
                            .frame(width: 6, height: 6)
                    }

                    Text(footerHostsPillText(hostsEmpty: hosts.isEmpty, health: health))
                        .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: sizing.rowHeight)
                .orbitNativeSidebarMenuIconSurface(isActive: false, cornerRadius: sizing.rowCornerRadius)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(footerHostsTooltip(hostsEmpty: hosts.isEmpty, health: health))
            .accessibilityLabel(OrbitL10n.tr("Manage Hosts"))
        }
        .padding(.horizontal, sizing.horizontalOuterPadding)
        .padding(.vertical, 6)
    }

    private func footerHostsPillText(hostsEmpty: Bool, health: OrbitFleetHealthSummary) -> String {
        if hostsEmpty {
            return store.bootState == .ready ? OrbitL10n.tr("Offline") : OrbitL10n.tr("Connecting")
        }
        if health.total > 1 {
            return "\(health.online)/\(health.total)"
        }
        if health.connecting > 0 {
            return OrbitL10n.tr("Connecting")
        }
        if health.offline > 0 {
            return OrbitL10n.tr("Offline")
        }
        return "\(health.online)/\(health.total)"
    }

    private func footerHostsTooltip(hostsEmpty: Bool, health: OrbitFleetHealthSummary) -> String {
        if hostsEmpty {
            return store.bootState == .ready ? OrbitL10n.tr("No host connected") : OrbitL10n.tr("Connecting…")
        }
        return OrbitL10n.fmt("%d of %d hosts online", health.online, health.total)
    }
}

// MARK: - Inline Finder-Style "New Group" Creation Row

private struct OrbitMacInlineCreateGroupRow: View {
    let hostId: String
    let projectRoot: String
    let moveAgentId: String?
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                .foregroundStyle(palette.accentSky)
                .frame(width: 16, height: 16)

            OrbitMacInlineRenameField(
                initialText: "",
                placeholder: OrbitL10n.tr("New group name…"),
                fontSize: sizing.titleFontSize,
                fontWeight: .medium,
                textColor: palette.isDark ? .orbitHex("#F1F2F7") : .orbitHex("#14161D"),
                onCommit: { title in
                    router.commitInlineCreateGroup(
                        hostId: hostId,
                        projectRoot: projectRoot,
                        title: title,
                        moveAgentId: moveAgentId
                    )
                },
                onCancel: {
                    router.cancelInlineCreateGroup()
                }
            )
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(palette.accentSky.opacity(0.75), lineWidth: 1)
            )
        }
        .padding(.leading, sizing.horizontalInnerPadding + 10)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
    }
}

// MARK: - Leaf Equatable Project Header Row (Isolated Hover, Drag/Drop, Inline Rename, Lazy Menu)

private struct OrbitMacProjectHeaderRow: View, Equatable {
    let model: OrbitSidebarProjectHeaderModel
    let isRenaming: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false

    static func == (lhs: OrbitMacProjectHeaderRow, rhs: OrbitMacProjectHeaderRow) -> Bool {
        lhs.router === rhs.router
            && lhs.sizing == rhs.sizing
            && lhs.isRenaming == rhs.isRenaming
            && lhs.model == rhs.model
    }

    var body: some View {
        let btnSize = sizing.actionButtonSize
        let rowContent = HStack(spacing: 6) {
            HStack(spacing: 7) {
                ZStack {
                    Image(systemName: model.isCollapsed ? "folder" : "folder.fill")
                        .font(.system(size: sizing.iconFontSize, weight: .medium))
                        .foregroundStyle(model.isCollapsed ? palette.fgMuted : palette.fgSecondary)
                        .opacity(isHovered && !isRenaming ? 0 : 1)

                    Image(systemName: "chevron.right")
                        .font(.system(size: max(10, sizing.metaFontSize), weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .rotationEffect(.degrees(model.isCollapsed ? 0 : 90))
                        .opacity(isHovered && !isRenaming ? 0.9 : 0)
                }
                .frame(width: 16, height: 16)
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: model.isCollapsed)

                if isRenaming {
                    OrbitMacInlineRenameField(
                        initialText: model.name,
                        placeholder: OrbitL10n.tr("Project name"),
                        fontSize: sizing.titleFontSize,
                        fontWeight: .medium,
                        textColor: palette.isDark ? .orbitHex("#F1F2F7") : .orbitHex("#14161D"),
                        onCommit: { newName in
                            router.commitInlineRenameProject(projectId: model.projectId, newName: newName)
                        },
                        onCancel: {
                            router.cancelInlineRename()
                        }
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(palette.accentSky.opacity(0.75), lineWidth: 1)
                    )
                } else {
                    HStack(spacing: 5) {
                        Text(model.name)
                            .font(.system(size: sizing.titleFontSize, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if model.showHostName, let hostName = model.hostDisplayName, let connState = model.hostConnectionState {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(hostStatusColor(connState))
                                    .frame(width: 5, height: 5)
                                Text(hostName)
                                    .font(.system(size: sizing.metaFontSize))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: 84, alignment: .leading)
                        }
                    }

                    Spacer(minLength: 4)
                }
            }

            if !isRenaming {
                if model.isOrganizing && !isHovered {
                    HStack(spacing: 4) {
                        OrbitMacSidebarSpinner(size: 11)
                        Text(OrbitL10n.tr("Organizing…"))
                            .font(.system(size: sizing.metaFontSize))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                } else if !isHovered {
                    if !model.isHostDisconnected {
                        collapsedBadgeView(model.collapsedBadge)
                    } else {
                        Color.clear.frame(width: btnSize + 2, height: btnSize)
                    }
                } else {
                    // Reserve trailing space for overlaid hover action buttons (optional Reconnect + `⋯` + `+`).
                    let count: CGFloat = model.isHostDisconnected ? 3 : 2
                    Color.clear.frame(width: count * btnSize + (count - 1) * 2 + 2, height: btnSize)
                }
            }
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        let interactiveRow = Group {
            if isRenaming {
                rowContent
                    .orbitNativeSidebarRowSurface(
                        isSelected: false,
                        isHovered: false,
                        isPressed: false,
                        cornerRadius: sizing.rowCornerRadius
                    )
            } else {
                Button {
                    withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                        router.toggleProjectCollapsed(model.projectId)
                    }
                } label: {
                    rowContent
                }
                .buttonStyle(
                    OrbitMacSidebarRowButtonStyle(
                        isSelected: model.collapsedHasSelectedChild,
                        externalHovered: isHovered,
                        cornerRadius: sizing.rowCornerRadius
                    )
                )
            }
        }
        .help(
            model.organizeStatusMessage
                ?? (model.hostDisplayName.map { "\($0) · \(model.primaryCwd)" } ?? model.primaryCwd)
        )
        .overlay(alignment: .trailing) {
            if !isRenaming && (isHovered || model.isHostDisconnected) {
                HStack(spacing: 2) {
                    if model.isHostDisconnected {
                        Button {
                            router.reconnectHost(model.hostId)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: sizing.metaFontSize, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help(OrbitL10n.tr("Reconnect"))
                    }

                    if isHovered {
                        Button {
                            OrbitMacSidebarNativeMenuController.shared.presentProjectMenu(
                                model: model,
                                router: router
                            )
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help(OrbitL10n.tr("More"))

                        Button {
                            router.startNewSession(hostId: model.hostId, cwd: model.primaryCwd)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: sizing.secondaryFontSize, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help("\(OrbitL10n.tr("New Conversation")) · \(model.name)")
                    }
                }
                .padding(.trailing, sizing.horizontalInnerPadding)
            }
        }
        .overlay(alignment: .top) {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(palette.accentSky)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .dropDestination(for: String.self) { items, _ in
            router.handleDrop(wireStrings: items, ontoProject: model)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .contextMenu {
            projectMenuItems()
        }

        if model.canReorder && !isRenaming {
            interactiveRow.draggable(
                OrbitSidebarDragPayload.project(
                    projectId: model.projectId,
                    hostId: model.hostId,
                    sortOrderKey: model.sortOrderKey
                ).encodeWireString()
            )
        } else {
            interactiveRow
        }
    }

    @ViewBuilder
    private func projectMenuItems() -> some View {
        Button {
            router.startNewSession(hostId: model.hostId, cwd: model.primaryCwd)
        } label: {
            Label(OrbitL10n.tr("New Conversation"), systemImage: "plus")
        }

        Button {
            router.beginInlineCreateGroup(
                projectId: model.projectId,
                hostId: model.hostId,
                projectRoot: model.primaryCwd
            )
        } label: {
            Label(OrbitL10n.tr("New Mission Workspace…"), systemImage: "square.stack.3d.up")
        }

        Button {
            router.organizeProjectWorkspaces(model: model)
        } label: {
            Label(
                model.isOrganizing ? OrbitL10n.tr("Organizing…") : OrbitL10n.tr("AI Organize Workspaces"),
                systemImage: "wand.and.stars"
            )
        }
        .disabled(model.isOrganizing || model.unclassifiedAgentIds.count < 2)

        Divider()

        Button {
            router.beginInlineRenameProject(model: model)
        } label: {
            Label(OrbitL10n.tr("Rename Project"), systemImage: "pencil")
        }

        Menu {
            Button("Cursor") {
                router.openInExternalEditor(editor: .cursor, cwd: model.primaryCwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
            Button("VS Code") {
                router.openInExternalEditor(editor: .vsCode, cwd: model.primaryCwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
            Button("Zed") {
                router.openInExternalEditor(editor: .zed, cwd: model.primaryCwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
            Button(OrbitL10n.tr("Terminal")) {
                router.openInExternalEditor(editor: .terminal, cwd: model.primaryCwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
        } label: {
            Label(OrbitL10n.tr("Open in External Editor"), systemImage: "macwindow")
        }

        if model.isLocalHost {
            Button {
                router.revealInFinder(path: model.primaryCwd)
            } label: {
                Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "folder")
            }
        }

        Button {
            router.copyText(model.primaryCwd, toastMessage: OrbitL10n.tr("Copied project path"))
        } label: {
            Label(OrbitL10n.tr("Copy Path"), systemImage: "doc.on.doc")
        }

        if model.isHostDisconnected {
            Button {
                router.reconnectHost(model.hostId)
            } label: {
                Label(OrbitL10n.tr("Reconnect"), systemImage: "arrow.clockwise")
            }
        }

        Divider()

        Button(role: .destructive) {
            router.confirmRemoveOrHideProject(model: model)
        } label: {
            Label(OrbitL10n.tr("Remove / Hide Project…"), systemImage: "trash")
        }
    }

    private func hostStatusColor(_ state: FfiConnectionState) -> Color {
        switch state {
        case .onlineDirect, .onlineRelay:
            return palette.direct
        case .connectingDirect, .connectingRelay:
            return palette.warning
        case .disconnected:
            return palette.fgFaint
        }
    }

    @ViewBuilder
    private func collapsedBadgeView(_ badge: OrbitMacCollapsedProjectBadge) -> some View {
        switch badge {
        case .approval:
            Circle()
                .fill(palette.warning)
                .frame(width: 6, height: 6)
                .padding(.trailing, 3)
        case .running:
            OrbitMacSidebarSpinner(size: 12)
                .padding(.trailing, 2)
        case .unread:
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6, height: 6)
                .padding(.trailing, 3)
        case .timer:
            Image(systemName: "alarm")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgFaint)
                .padding(.trailing, 2)
        case let .count(total):
            Text("\(total)")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(palette.fgFaint)
                .padding(.trailing, 2)
        case .none:
            EmptyView()
        }
    }
}

// MARK: - Leaf Equatable Curated Mission Workspace Header Row & Inline Peer Directory Popover

private struct OrbitMacWorkspaceHeaderRow: View, Equatable {
    let model: OrbitSidebarWorkspaceHeaderModel
    let isRenaming: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false
    @State private var isPeerPopoverPresented: Bool = false

    static func == (lhs: OrbitMacWorkspaceHeaderRow, rhs: OrbitMacWorkspaceHeaderRow) -> Bool {
        lhs.router === rhs.router
            && lhs.sizing == rhs.sizing
            && lhs.isRenaming == rhs.isRenaming
            && lhs.model == rhs.model
    }

    var body: some View {
        let btnSize = sizing.actionButtonSize
        let rowContent = HStack(spacing: 6) {
            HStack(spacing: 7) {
                leadingSignalGlyph()
                    .frame(width: 16, height: 16)

                if isRenaming {
                    OrbitMacInlineRenameField(
                        initialText: model.title,
                        placeholder: OrbitL10n.tr("Workspace title"),
                        fontSize: sizing.titleFontSize,
                        fontWeight: .medium,
                        textColor: palette.isDark ? .orbitHex("#F1F2F7") : .orbitHex("#14161D"),
                        onCommit: { newTitle in
                            router.commitInlineRenameWorkspace(
                                hostId: model.hostId,
                                workspaceId: model.workspaceId,
                                newTitle: newTitle
                            )
                        },
                        onCancel: {
                            router.cancelInlineRename()
                        }
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(palette.accentSky.opacity(0.75), lineWidth: 1)
                    )
                } else {
                    HStack(spacing: 4) {
                        Text(model.title)
                            .font(.system(size: sizing.titleFontSize, weight: .medium))
                            .foregroundStyle(
                                model.collapsedHasSelectedMember || isHovered
                                    ? palette.fgPrimary
                                    : palette.fgSecondary
                            )
                            .lineLimit(1)

                        if model.isCollapsed, let subtitle = model.soleMemberSubtitle, !subtitle.isEmpty {
                            Text("· \(subtitle)")
                                .font(.system(size: sizing.metaFontSize))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)
                }
            }

            if !isRenaming {
                // Reserve clean trailing space for overlaid hover `⋯` + clickable peer count pill (`3 ▾`) or `+`
                let trailingWidth: CGFloat = (isHovered ? btnSize + 4 : 0) + (model.peerCount > 0 ? 36 : btnSize)
                Color.clear.frame(width: trailingWidth, height: btnSize)
            }
        }
        .padding(.leading, sizing.horizontalInnerPadding + model.leadingIndent)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        Group {
            if isRenaming {
                rowContent
                    .orbitNativeSidebarRowSurface(
                        isSelected: false,
                        isHovered: false,
                        isPressed: false,
                        cornerRadius: sizing.rowCornerRadius
                    )
            } else {
                Button {
                    router.selectCuratedWorkspace(model)
                } label: {
                    rowContent
                }
                .buttonStyle(
                    OrbitMacSidebarRowButtonStyle(
                        isSelected: model.collapsedHasSelectedMember,
                        externalHovered: isHovered,
                        cornerRadius: sizing.rowCornerRadius
                    )
                )
            }
        }
        .overlay(alignment: .trailing) {
            if !isRenaming {
                HStack(spacing: 3) {
                    if isHovered {
                        Button {
                            OrbitMacSidebarNativeMenuController.shared.presentWorkspaceMenu(
                                model: model,
                                router: router
                            )
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help(OrbitL10n.tr("Workspace options"))
                    }

                    if model.peerCount > 0 {
                        Button {
                            isPeerPopoverPresented.toggle()
                        } label: {
                            HStack(spacing: 2) {
                                Text("\(model.peerCount)")
                                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                                    .monospacedDigit()
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                            }
                            .foregroundStyle(isPeerPopoverPresented ? palette.fgPrimary : palette.fgMuted)
                            .padding(.horizontal, 6)
                            .frame(height: max(18, btnSize - 2))
                            .background(
                                Capsule()
                                    .fill(Color(nsColor: isPeerPopoverPresented ? .systemFill : .quaternarySystemFill))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Show workspace peer conversations"))
                        .popover(isPresented: $isPeerPopoverPresented, arrowEdge: .trailing) {
                            OrbitMacWorkspacePeerPopoverView(
                                model: model,
                                router: router,
                                onDismiss: { isPeerPopoverPresented = false }
                            )
                            .environment(\.orbitPalette, palette)
                        }
                    } else {
                        Button {
                            router.spawnWorkspacePeer(model: model)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help(OrbitL10n.tr("New Peer Conversation"))
                    }
                }
                .padding(.trailing, sizing.horizontalInnerPadding)
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: sizing.rowCornerRadius, style: .continuous)
                    .strokeBorder(palette.accentSky, lineWidth: 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: sizing.rowCornerRadius, style: .continuous)
                            .fill(palette.accentSky.opacity(0.09))
                    )
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .dropDestination(for: String.self) { items, _ in
            router.handleDrop(wireStrings: items, ontoWorkspace: model)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .help(workspaceTooltip())
        .contextMenu {
            workspaceMenuItems()
        }
    }

    @ViewBuilder
    private func leadingSignalGlyph() -> some View {
        switch model.signal {
        case .conflict:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.warning)
        case .awaitingPermission:
            Circle()
                .fill(palette.warning)
                .frame(width: 6.5, height: 6.5)
        case .error:
            Circle()
                .fill(palette.danger)
                .frame(width: 6.5, height: 6.5)
        case .running:
            OrbitMacSidebarSpinner(size: 12)
        case .unread:
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6.5, height: 6.5)
        case .timer:
            Image(systemName: "alarm")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgFaint)
        case .idle:
            Image(systemName: model.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up")
                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func workspaceTooltip() -> String {
        var parts: [String] = [model.title]
        if let branch = model.gitBranch, !branch.isEmpty {
            parts.append("⎇ \(branch)")
        }
        if model.hasConflict {
            parts.append(OrbitL10n.tr("Conflict requires resolution"))
        }
        parts.append(OrbitProjectMatcher.formatTildeProjectPath(model.cwd))
        return parts.joined(separator: "\n")
    }

    @ViewBuilder
    private func workspaceMenuItems() -> some View {
        Button {
            router.spawnWorkspacePeer(model: model)
        } label: {
            Label(OrbitL10n.tr("New Peer Conversation"), systemImage: "plus")
        }

        Button {
            router.openWorkspaceMissionBoard(model)
        } label: {
            Label(OrbitL10n.tr("Open Mission Board"), systemImage: "rectangle.3.group")
        }

        Button {
            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                router.toggleWorkspaceExpanded(model)
            }
        } label: {
            Label(
                model.isCollapsed ? OrbitL10n.tr("Expand in Sidebar") : OrbitL10n.tr("Collapse in Sidebar"),
                systemImage: model.isCollapsed ? "chevron.down" : "chevron.right"
            )
        }

        Divider()

        Button {
            router.beginInlineRenameWorkspace(model: model)
        } label: {
            Label(OrbitL10n.tr("Rename Workspace"), systemImage: "pencil")
        }

        let siblings = router.siblingCuratedWorkspaces(for: model)
        if !siblings.isEmpty {
            Menu {
                ForEach(siblings, id: \.workspaceId) { target in
                    Button {
                        router.confirmMergeWorkspace(source: model, target: target)
                    } label: {
                        Label(target.title, systemImage: "square.stack.3d.up")
                    }
                }
            } label: {
                Label(OrbitL10n.tr("Merge Into…"), systemImage: "arrow.merge")
            }
        }

        if model.hasConflict {
            Button {
                router.resolveWorkspaceConflict(model: model)
            } label: {
                Label(OrbitL10n.tr("Resolve Conflict"), systemImage: "checkmark.shield")
            }
        }

        if let primaryAgentId = model.primaryAgentId, (model.isWorktree || model.isProjectGitRepo) {
            let direction: FfiWorktreeHandoffDirection = model.isWorktree ? .worktreeToLocal : .localToWorktree
            Button {
                router.openWorktreeHandoff(hostId: model.hostId, agentId: primaryAgentId, direction: direction)
            } label: {
                Label(
                    model.isWorktree ? OrbitL10n.tr("Apply to Local…") : OrbitL10n.tr("Move to Worktree…"),
                    systemImage: "arrow.left.arrow.right"
                )
            }
        }

        Divider()

        Button {
            router.copyText(model.cwd, toastMessage: OrbitL10n.tr("Copied workspace path"))
        } label: {
            Label(OrbitL10n.tr("Copy Worktree Path"), systemImage: "doc.on.doc")
        }

        Menu {
            Button("Cursor") {
                router.openInExternalEditor(editor: .cursor, cwd: model.cwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
            Button("VS Code") {
                router.openInExternalEditor(editor: .vsCode, cwd: model.cwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
            Button("Zed") {
                router.openInExternalEditor(editor: .zed, cwd: model.cwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
            Button(OrbitL10n.tr("Terminal")) {
                router.openInExternalEditor(editor: .terminal, cwd: model.cwd, isLocalHost: model.isLocalHost, sshAlias: model.sshAlias)
            }
        } label: {
            Label(OrbitL10n.tr("Open in External Editor"), systemImage: "macwindow")
        }

        Divider()

        Button {
            router.ungroupWorkspace(model: model)
        } label: {
            Label(OrbitL10n.tr("Ungroup Conversations"), systemImage: "folder.badge.minus")
        }

        Button(role: .destructive) {
            router.confirmArchiveWorkspace(model: model)
        } label: {
            Label(OrbitL10n.tr("Archive Workspace…"), systemImage: "archivebox")
        }
    }
}

/// Inline peer directory popover opened from a Curated Mission Workspace's trailing `3 ▾` pill.
private struct OrbitMacWorkspacePeerPopoverView: View {
    let model: OrbitSidebarWorkspaceHeaderModel
    let router: OrbitMacSidebarActionRouter
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var filterText: String = ""

    private var workspace: FfiSidebarWorkspaceGroup? {
        let key = OrbitMacSidebarPresentation.workspaceKey(hostId: model.hostId, workspaceId: model.workspaceId)
        return router.structuralIndex?.workspaceByKey[key]
    }

    private var visiblePeers: [FfiSidebarConversation] {
        let all = (workspace?.conversations ?? []).filter {
            OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent)
        }
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter { conv in
            let title = OrbitMacSidebarPresentation.effectiveTitle(for: conv.agent)
            if OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: title) != nil {
                return true
            }
            if let handle = conv.agent.handle,
               OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: handle) != nil {
                return true
            }
            return false
        }
    }

    var body: some View {
        let allVisible = (workspace?.conversations ?? []).filter {
            OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent)
        }
        let peers = visiblePeers
        let selectedHost = router.store?.fleet.selectedHostId
        let selectedAgent = router.store?.fleet.selectedAgentId

        VStack(spacing: 0) {
            // Popover header
            HStack(spacing: 6) {
                Image(systemName: model.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if let branch = model.gitBranch, !branch.isEmpty {
                        Text(branch)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    onDismiss()
                    router.openWorkspaceMissionBoard(model)
                } label: {
                    Image(systemName: "rectangle.3.group")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                .help(OrbitL10n.tr("Open Mission Board"))

                Button {
                    onDismiss()
                    router.toggleWorkspaceExpanded(model)
                } label: {
                    Image(systemName: model.isCollapsed ? "list.bullet.indent" : "list.bullet")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                .help(model.isCollapsed ? OrbitL10n.tr("Expand in Sidebar") : OrbitL10n.tr("Collapse in Sidebar"))

                Button {
                    onDismiss()
                    router.spawnWorkspacePeer(model: model)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                .help(OrbitL10n.tr("New Peer Conversation"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            if model.hasConflict {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.warning)
                    Text(OrbitL10n.tr("Workspace conflict detected"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(OrbitL10n.tr("Resolve")) {
                        router.resolveWorkspaceConflict(model: model)
                        onDismiss()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.warning)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(palette.warning.opacity(0.12))
            }

            if allVisible.count >= 4 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)
                    TextField(OrbitL10n.tr("Filter peers…"), text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(Color(nsColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            OrbitMacHairline()

            if peers.isEmpty {
                VStack(spacing: 8) {
                    Text(
                        allVisible.isEmpty
                            ? OrbitL10n.tr("No peer conversations yet")
                            : OrbitL10n.tr("No matching peers")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(peers, id: \.agent.agentId) { conv in
                            let title = OrbitMacSidebarPresentation.effectiveTitle(for: conv.agent)
                            let isSelected = selectedHost == conv.hostId && selectedAgent == conv.agent.agentId
                            let isUnread = OrbitMacSidebarPresentation.isEffectiveUnread(
                                conversation: conv,
                                selectedHostId: selectedHost,
                                selectedAgentId: selectedAgent,
                                isConversationMode: true,
                                isDraftNewSession: false
                            )
                            let glyph = OrbitMacSidebarPresentation.resolveLeftGlyph(
                                agent: conv.agent,
                                isWorktree: conv.isWorktree,
                                isUnread: isUnread
                            )
                            Button {
                                router.selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                                onDismiss()
                            } label: {
                                HStack(spacing: 7) {
                                    OrbitMacSidebarLeftGlyphSlot(
                                        glyph: glyph,
                                        worktreeBranch: conv.agent.worktreeBranch
                                    )
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 4) {
                                            Text(title)
                                                .font(.system(size: 12.5, weight: (isSelected || isUnread) ? .medium : .regular))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            if let handle = conv.agent.handle, !handle.isEmpty {
                                                Text(handle.hasPrefix("@") ? handle : "@\(handle)")
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundStyle(palette.fgFaint)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Text("\(conv.agent.providerLabel) · \(conv.agent.statusLabel)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    if conv.agent.isRunningOrAsync {
                                        OrbitMacSidebarSpinner(size: 11.5)
                                    } else if let epoch = OrbitMacSidebarPresentation.parseRfc3339EpochSec(conv.agent.updatedAtRfc3339) {
                                        OrbitSidebarRelativeTimeText(epochSec: epoch, fontSize: 10.5)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: isSelected, cornerRadius: 7))
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(width: 300)
    }
}

// MARK: - Leaf Equatable Conversation Row (120Hz Virtualized, Fuzzy Highlight, Inline Rename, Drag & Drop)

private struct OrbitMacConversationRow: View, Equatable {
    let model: OrbitSidebarConversationRowModel
    let isRenaming: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false

    static func == (lhs: OrbitMacConversationRow, rhs: OrbitMacConversationRow) -> Bool {
        lhs.router === rhs.router
            && lhs.sizing == rhs.sizing
            && lhs.isRenaming == rhs.isRenaming
            && lhs.model == rhs.model
    }

    var body: some View {
        let isEmphasized = model.isSelected || model.isUnread
        let btnSize = sizing.actionButtonSize

        let rowContent = HStack(spacing: 6) {
            HStack(spacing: 7) {
                OrbitMacSidebarLeftGlyphSlot(
                    glyph: model.leftGlyph,
                    worktreeBranch: model.worktreeBranch
                )

                if isRenaming {
                    OrbitMacInlineRenameField(
                        initialText: model.title,
                        placeholder: OrbitL10n.tr("Conversation title"),
                        fontSize: sizing.titleFontSize,
                        fontWeight: isEmphasized ? .medium : .regular,
                        textColor: palette.isDark ? .orbitHex("#F1F2F7") : .orbitHex("#14161D"),
                        onCommit: { newTitle in
                            router.commitInlineRenameConversation(
                                hostId: model.hostId,
                                agentId: model.agentId,
                                newTitle: newTitle
                            )
                        },
                        onCancel: {
                            router.cancelInlineRename()
                        }
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(palette.accentSky.opacity(0.75), lineWidth: 1)
                    )
                } else {
                    titleTextView(isEmphasized: isEmphasized)
                        .lineLimit(1)

                    Spacer(minLength: 4)
                }
            }

            if !isRenaming {
                if isHovered {
                    // Reserve space for overlaid lazy hover action buttons (Archive + More).
                    let count: CGFloat = model.canQuickArchive ? 2 : 1
                    Color.clear.frame(width: count * btnSize + (count - 1) * 2 + 2, height: btnSize)
                } else {
                    HStack(spacing: 6) {
                        if let contextLabel = model.contextLabel, !contextLabel.isEmpty {
                            Text(contextLabel)
                                .font(.system(size: sizing.metaFontSize))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                                .frame(maxWidth: 72, alignment: .trailing)
                        }

                        if model.isRunning {
                            OrbitMacSidebarSpinner(size: 12.5)
                                .accessibilityLabel(OrbitL10n.tr("Running"))
                        } else if model.hasUnsentDraft {
                            Text(OrbitL10n.tr("Draft"))
                                .font(.system(size: max(9.5, sizing.metaFontSize - 0.5), weight: .medium))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(palette.warning.opacity(0.12), in: Capsule())
                        } else if let epochSec = model.updatedEpochSec {
                            OrbitSidebarRelativeTimeText(epochSec: epochSec, fontSize: sizing.metaFontSize)
                        }
                    }
                }
            }
        }
        .padding(.leading, sizing.horizontalInnerPadding + model.leadingIndent)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .overlay(alignment: .leading) {
            if model.isGroupedChild {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 1)
                    .padding(.vertical, 3)
                    .padding(.leading, sizing.horizontalInnerPadding + 7)
            }
        }

        let interactiveRow = Group {
            if isRenaming {
                rowContent
                    .orbitNativeSidebarRowSurface(
                        isSelected: model.isSelected,
                        isHovered: false,
                        isPressed: false,
                        cornerRadius: sizing.rowCornerRadius
                    )
            } else {
                Button {
                    router.selectSession(hostId: model.hostId, agentId: model.agentId)
                } label: {
                    rowContent
                }
                .buttonStyle(
                    OrbitMacSidebarRowButtonStyle(
                        isSelected: model.isSelected,
                        externalHovered: isHovered,
                        cornerRadius: sizing.rowCornerRadius
                    )
                )
            }
        }
        .overlay {
            if model.isKeyboardFocused {
                RoundedRectangle(cornerRadius: sizing.rowCornerRadius, style: .continuous)
                    .strokeBorder(palette.accentSky.opacity(0.85), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(palette.accentSky)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .overlay(alignment: .trailing) {
            // Mount trailing Archive & `⋯` controls lazily ONLY while hovered. Clicking `⋯` opens
            // an AppKit `NSMenu` decoupled from `isHovered` so moving onto menu items never drops actions.
            if isHovered && !isRenaming {
                HStack(spacing: 2) {
                    if model.canQuickArchive {
                        Button {
                            router.archiveConversation(hostId: model.hostId, agentId: model.agentId)
                        } label: {
                            Image(systemName: "archivebox")
                                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help(OrbitL10n.tr("Archive"))
                    }

                    Button {
                        OrbitMacSidebarNativeMenuController.shared.presentConversationMenu(
                            model: model,
                            router: router
                        )
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: btnSize, height: btnSize)
                    }
                    .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                    .help(OrbitL10n.tr("More"))
                }
                .padding(.trailing, sizing.horizontalInnerPadding)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .help(model.tooltip)
        .dropDestination(for: String.self) { items, _ in
            router.handleDrop(wireStrings: items, ontoConversation: model)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .contextMenu {
            conversationMenuItems()
        }
        .accessibilityAction(named: model.isPinned ? OrbitL10n.tr("Unpin") : OrbitL10n.tr("Pin")) {
            router.setPinned(hostId: model.hostId, agentId: model.agentId, pinned: !model.isPinned)
        }
        .accessibilityAction(named: model.isUnread ? OrbitL10n.tr("Mark Read") : OrbitL10n.tr("Mark Unread")) {
            if !model.isForegroundRunning {
                router.setUnread(hostId: model.hostId, agentId: model.agentId, unread: !model.isUnread)
            }
        }
        .accessibilityAction(named: OrbitL10n.tr("Rename")) {
            router.beginInlineRenameConversation(model: model)
        }
        .accessibilityAction(named: OrbitL10n.tr("Archive")) {
            router.archiveConversation(hostId: model.hostId, agentId: model.agentId)
        }

        if let dragWire = makeDragPayloadString(), !isRenaming {
            interactiveRow.draggable(dragWire)
        } else {
            interactiveRow
        }
    }

    private func makeDragPayloadString() -> String? {
        switch model.sectionKind {
        case .pinned:
            return OrbitSidebarDragPayload.pinnedConversation(
                threadKey: model.threadKey,
                hostId: model.hostId,
                agentId: model.agentId
            ).encodeWireString()
        case .workspace, .unclassified:
            guard let projectId = model.projectId else { return nil }
            return OrbitSidebarDragPayload.conversation(
                threadKey: model.threadKey,
                hostId: model.hostId,
                agentId: model.agentId,
                projectId: projectId,
                sourceWorkspaceId: model.sectionKind == .workspace ? model.workspaceId : nil,
                scopeKey: model.scopeKey
            ).encodeWireString()
        case .attention:
            return nil
        }
    }

    @ViewBuilder
    private func titleTextView(isEmphasized: Bool) -> some View {
        let baseWeight: Font.Weight = isEmphasized ? .medium : .regular
        let foreground: Color = (isEmphasized || model.isAlertOrActive || isHovered)
            ? palette.fgPrimary
            : palette.fgSecondary

        if let indices = model.matchedTitleIndices, !indices.isEmpty {
            let segments = OrbitFuzzyMatcher.splitHighlightSegments(model.title, indices: indices)
            let attributed: AttributedString = {
                var result = AttributedString()
                for seg in segments {
                    var part = AttributedString(seg.text)
                    if seg.matched {
                        part.font = .system(size: sizing.titleFontSize, weight: .semibold)
                        part.foregroundColor = palette.fgPrimary
                        part.backgroundColor = palette.accentSky.opacity(0.18)
                    } else {
                        part.font = .system(size: sizing.titleFontSize, weight: baseWeight)
                        part.foregroundColor = foreground
                    }
                    result.append(part)
                }
                return result
            }()
            Text(attributed)
        } else {
            Text(model.title)
                .font(.system(size: sizing.titleFontSize, weight: baseWeight))
                .foregroundStyle(foreground)
        }
    }

    @ViewBuilder
    private func conversationMenuItems() -> some View {
        // 1. Open in Peer Split
        if router.canOpenInPeerSplit(hostId: model.hostId, agentId: model.agentId) {
            Button {
                router.openInPeerSplit(hostId: model.hostId, agentId: model.agentId, title: model.title)
            } label: {
                Label(OrbitL10n.tr("Open in Peer Split"), systemImage: "rectangle.split.2x1")
            }
        }

        // 2. Pin / Unpin
        Button {
            router.setPinned(hostId: model.hostId, agentId: model.agentId, pinned: !model.isPinned)
        } label: {
            Label(
                model.isPinned ? OrbitL10n.tr("Unpin") : OrbitL10n.tr("Pin"),
                systemImage: model.isPinned ? "pin.slash" : "pin"
            )
        }

        // 3. Mark Read / Unread
        if !model.isForegroundRunning {
            Button {
                router.setUnread(hostId: model.hostId, agentId: model.agentId, unread: !model.isUnread)
            } label: {
                Label(
                    model.isUnread ? OrbitL10n.tr("Mark Read") : OrbitL10n.tr("Mark Unread"),
                    systemImage: model.isUnread ? "checkmark.circle" : "envelope.badge"
                )
            }
        }

        // 4. Rename
        Button {
            router.beginInlineRenameConversation(model: model)
        } label: {
            Label(OrbitL10n.tr("Rename"), systemImage: "pencil")
        }

        Divider()

        // 5. Fork Conversation
        if model.isProjectGitRepo {
            Menu {
                Button {
                    router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: false)
                } label: {
                    Label(OrbitL10n.tr("Fork Here"), systemImage: "arrow.triangle.branch")
                }
                Button {
                    router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: true)
                } label: {
                    Label(OrbitL10n.tr("Fork in New Worktree"), systemImage: "plus.square.on.square")
                }
            } label: {
                Label(OrbitL10n.tr("Fork Conversation"), systemImage: "arrow.triangle.branch")
            }
        } else {
            Button {
                router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: false)
            } label: {
                Label(OrbitL10n.tr("Fork Conversation"), systemImage: "arrow.triangle.branch")
            }
        }

        // 6. Move to Group
        let projectWorkspaces = router.curatedWorkspaces(forProjectId: model.projectId)
        let isInCuratedGroup = projectWorkspaces.contains { $0.workspaceId == model.workspaceId }
        if model.projectId != nil {
            Menu {
                ForEach(projectWorkspaces.filter { $0.workspaceId != model.workspaceId }, id: \.workspaceId) { ws in
                    Button {
                        router.moveConversationToWorkspace(
                            hostId: model.hostId,
                            agentId: model.agentId,
                            targetWorkspaceId: ws.workspaceId
                        )
                    } label: {
                        Label(ws.title, systemImage: "square.stack.3d.up")
                    }
                }

                if let projectId = model.projectId,
                   let project = router.structuralIndex?.projectById[projectId] {
                    if !projectWorkspaces.filter({ $0.workspaceId != model.workspaceId }).isEmpty {
                        Divider()
                    }
                    Button {
                        router.beginInlineCreateGroup(
                            projectId: project.id,
                            hostId: project.hostId,
                            projectRoot: project.primaryCwd,
                            moveAgentId: model.agentId
                        )
                    } label: {
                        Label(OrbitL10n.tr("New Group…"), systemImage: "plus")
                    }
                }

                if isInCuratedGroup {
                    Divider()
                    Button {
                        router.moveConversationToWorkspace(
                            hostId: model.hostId,
                            agentId: model.agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true
                        )
                    } label: {
                        Label(OrbitL10n.tr("Remove from Group"), systemImage: "folder.badge.minus")
                    }
                }
            } label: {
                Label(OrbitL10n.tr("Move to Group"), systemImage: "square.stack.3d.up")
            }
        }

        // 10. Worktree Handoff
        if model.isWorktree || model.isProjectGitRepo {
            let direction: FfiWorktreeHandoffDirection = model.isWorktree ? .worktreeToLocal : .localToWorktree
            Button {
                router.openWorktreeHandoff(hostId: model.hostId, agentId: model.agentId, direction: direction)
            } label: {
                Label(
                    model.isWorktree
                        ? OrbitL10n.tr("Worktree Handoff (Apply to Local)…")
                        : OrbitL10n.tr("Worktree Handoff (Move to Worktree)…"),
                    systemImage: "arrow.left.arrow.right"
                )
            }
        }

        Divider()

        // 7. Summarize
        Button {
            router.summarizeConversation(hostId: model.hostId, agentId: model.agentId)
        } label: {
            Label(OrbitL10n.tr("Summarize"), systemImage: "doc.text")
        }

        // 8. Export Transcript…
        Button {
            router.openExportTranscript(hostId: model.hostId, agentId: model.agentId)
        } label: {
            Label(OrbitL10n.tr("Export Transcript…"), systemImage: "square.and.arrow.up")
        }

        // 9. Copy Code Blocks…
        Button {
            router.openCopyCodeBlocks(hostId: model.hostId, agentId: model.agentId)
        } label: {
            Label(OrbitL10n.tr("Copy Code Blocks…"), systemImage: "chevron.left.forwardslash.chevron.right")
        }

        // 11. Copy Session ID
        Button {
            router.copyText(model.agentId, toastMessage: OrbitL10n.tr("Copied session ID"))
        } label: {
            Label(OrbitL10n.tr("Copy Session ID"), systemImage: "doc.on.doc")
        }

        Divider()

        // 12. Detach Runtime
        Button {
            router.detachConversation(hostId: model.hostId, agentId: model.agentId)
        } label: {
            Label(OrbitL10n.tr("Detach Runtime"), systemImage: "bolt.slash")
        }

        // 13. Reclaim Conversation
        Button {
            router.reclaimConversation(hostId: model.hostId, agentId: model.agentId)
        } label: {
            Label(OrbitL10n.tr("Reclaim Conversation"), systemImage: "tray.and.arrow.down")
        }
        .disabled(model.isForegroundRunning)

        Divider()

        // 14. Archive
        Button {
            router.archiveConversation(hostId: model.hostId, agentId: model.agentId)
        } label: {
            Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
        }

        // 15. Delete Permanently
        Button(role: .destructive) {
            router.confirmDeleteConversation(model: model)
        } label: {
            Label(OrbitL10n.tr("Delete Permanently…"), systemImage: "trash")
        }
    }
}

/// Fixed `16×16` leading status icon slot for sidebar conversation rows.
///
/// Uses a concrete `Color.clear` backing layer (never bare `EmptyView()`) so SwiftUI's `HStack`
/// always reserves both the `16pt` icon column and the inter-item spacing even when `glyph == .none`,
/// keeping every conversation title vertically locked at the exact same X position.
struct OrbitMacSidebarLeftGlyphSlot: View {
    static let slotSize: CGFloat = 16

    let glyph: OrbitMacSidebarLeftGlyph
    var worktreeBranch: String? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        ZStack {
            Color.clear
            switch glyph {
            case .awaitingPermissionDot:
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Needs Attention"))
            case .errorDot:
                Circle()
                    .fill(palette.danger)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Error"))
            case .unreadDot:
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 6, height: 6)
            case .timerIcon:
                Image(systemName: "alarm")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgFaint)
                    .help(OrbitL10n.tr("Timer armed"))
            case .worktreeIcon:
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgFaint)
                    .help(worktreeBranch ?? "Worktree")
            case .none:
                EmptyView()
            }
        }
        .frame(width: Self.slotSize, height: Self.slotSize)
    }
}

// MARK: - Quiet Borderless Top-Level Sidebar Navigation Row

private struct OrbitMacSidebarNavRow: View {
    let title: String
    let systemImage: String
    let shortcutHint: String?
    var badgeCount: Int = 0
    var badgeTint: Color? = nil
    let isSelected: Bool
    var showTrailingSpinner: Bool = false
    var showUpdateDot: Bool = false
    let sizing: OrbitMacNativeSidebarSizing
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: sizing.iconFontSize, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(isSelected || isHovered ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 16, height: 16)

                Text(title)
                    .font(.system(size: sizing.titleFontSize, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected || isHovered ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if showTrailingSpinner {
                    OrbitMacSidebarSpinner(size: 11)
                } else if showUpdateDot {
                    Circle()
                        .fill(palette.accentSky)
                        .frame(width: 6, height: 6)
                } else if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: sizing.metaFontSize, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(badgeTint ?? palette.fgMuted)
                } else if let shortcutHint, isHovered {
                    Text(shortcutHint)
                        .font(.system(size: sizing.metaFontSize, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            OrbitMacSidebarRowButtonStyle(
                isSelected: isSelected,
                externalHovered: isHovered,
                cornerRadius: sizing.rowCornerRadius
            )
        )
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(OrbitMotion.fast) {
                    isHovered = hovering
                }
            }
        }
        .help(shortcutHint.map { "\(title) (\($0))" } ?? title)
        .accessibilityLabel(title)
        .accessibilityValue(badgeCount > 0 ? OrbitL10n.fmt("%d pending", badgeCount) : "")
    }
}

// MARK: - Native macOS System Vibrancy Sidebar Surfaces & Press-Aware Button Styles

/// Official AppKit macOS native separator matching Liquid Glass & vibrancy sidebars.
private struct OrbitMacNativeSidebarSeparator: View {
    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 0.5)
    }
}

/// Official AppKit macOS 14+ translucent vibrancy fills (`NSColor.systemFill` ramp) that adapt
/// automatically across Light/Dark Mode, Vibrancy, and macOS 26/27 Liquid Glass with zero opaque patches.
enum OrbitMacNativeSidebarColors {
    static var selectedFill: Color { Color(nsColor: .systemFill) }
    static var selectedPressedOverlay: Color { Color(nsColor: .quaternarySystemFill) }
    static var pressedFill: Color { Color(nsColor: .secondarySystemFill) }
    static var hoverFill: Color { Color(nsColor: .tertiarySystemFill) }
}

private struct OrbitMacNativeSidebarRowSurface: ViewModifier {
    let isSelected: Bool
    let isHovered: Bool
    let isPressed: Bool
    var cornerRadius: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let visualState: Int = {
            if isSelected {
                return isPressed ? 4 : 3
            }
            if isPressed { return 2 }
            if isHovered { return 1 }
            return 0
        }()
        let baseFill: Color = {
            switch visualState {
            case 4, 3: return OrbitMacNativeSidebarColors.selectedFill
            case 2: return OrbitMacNativeSidebarColors.pressedFill
            case 1: return OrbitMacNativeSidebarColors.hoverFill
            default: return Color.clear
            }
        }()

        content
            .background(
                ZStack {
                    shape.fill(baseFill)
                    if visualState == 4 {
                        shape.fill(OrbitMacNativeSidebarColors.selectedPressedOverlay)
                    }
                }
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: visualState)
            )
            .contentShape(shape)
    }
}

private struct OrbitMacSidebarRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    var externalHovered: Bool? = nil
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        OrbitMacSidebarRowButtonBody(
            configuration: configuration,
            isSelected: isSelected,
            externalHovered: externalHovered,
            cornerRadius: cornerRadius
        )
    }
}

private struct OrbitMacSidebarRowButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isSelected: Bool
    let externalHovered: Bool?
    let cornerRadius: CGFloat

    @State private var localHovered: Bool = false

    var body: some View {
        if let externalHovered {
            configuration.label
                .orbitNativeSidebarRowSurface(
                    isSelected: isSelected,
                    isHovered: externalHovered,
                    isPressed: configuration.isPressed,
                    cornerRadius: cornerRadius
                )
        } else {
            configuration.label
                .orbitNativeSidebarRowSurface(
                    isSelected: isSelected,
                    isHovered: localHovered,
                    isPressed: configuration.isPressed,
                    cornerRadius: cornerRadius
                )
                .onHover { hovering in
                    localHovered = hovering
                }
        }
    }
}

private struct OrbitMacSidebarIconButtonStyle: ButtonStyle {
    var isActive: Bool = false
    var cornerRadius: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        OrbitMacSidebarIconButtonBody(
            configuration: configuration,
            isActive: isActive,
            cornerRadius: cornerRadius
        )
    }
}

private struct OrbitMacSidebarIconButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isActive: Bool
    let cornerRadius: CGFloat

    @State private var isHovered: Bool = false

    var body: some View {
        configuration.label
            .orbitNativeSidebarRowSurface(
                isSelected: isActive,
                isHovered: isHovered,
                isPressed: configuration.isPressed,
                cornerRadius: cornerRadius
            )
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

private struct OrbitMacNativeSidebarMenuIconModifier: ViewModifier {
    let isActive: Bool
    let cornerRadius: CGFloat
    @State private var isHovered: Bool = false

    func body(content: Content) -> some View {
        content
            .orbitNativeSidebarRowSurface(
                isSelected: isActive,
                isHovered: isHovered,
                isPressed: false,
                cornerRadius: cornerRadius
            )
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

private extension View {
    func orbitNativeSidebarRowSurface(
        isSelected: Bool,
        isHovered: Bool,
        isPressed: Bool,
        cornerRadius: CGFloat = 8
    ) -> some View {
        modifier(
            OrbitMacNativeSidebarRowSurface(
                isSelected: isSelected,
                isHovered: isHovered,
                isPressed: isPressed,
                cornerRadius: cornerRadius
            )
        )
    }

    func orbitNativeSidebarMenuIconSurface(isActive: Bool, cornerRadius: CGFloat = 6) -> some View {
        modifier(OrbitMacNativeSidebarMenuIconModifier(isActive: isActive, cornerRadius: cornerRadius))
    }
}

// MARK: - Lightweight GPU-Composited Monochrome Activity Spinner

private struct OrbitMacSidebarSpinner: View {
    var size: CGFloat = 12.5

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSpinning: Bool = false

    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.78)
            .stroke(
                palette.fgSecondary,
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
            )
            .frame(width: size, height: size)
            .rotationEffect(.degrees(isSpinning ? 360 : 0))
            .animation(
                isSpinning && !reduceMotion
                    ? .linear(duration: 0.85).repeatForever(autoreverses: false)
                    : nil,
                value: isSpinning
            )
            .task(id: reduceMotion) {
                isSpinning = false
                guard !reduceMotion else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                isSpinning = true
            }
            .onDisappear {
                isSpinning = false
            }
    }
}
