import SwiftUI
import UIKit

@MainActor
final class StageTurnActions: ObservableObject {
    private weak var store: OrbitIosStore?
    let scopedHostId: String?
    let scopedAgentId: String?
    let scopedCwd: String?
    let allowRewind: Bool
    let allowInterrupt: Bool
    let allowFork: Bool
    var onQuoteReply: ((String, String) -> Void)?
    var onOpenFile: ((String?, Int?, Int?) -> Void)?
    var onOpenDiff: ((String?) -> Void)?
    var onOpenDirectImage: ((String, String, String) -> Void)?
    var onNavigateAgent: ((String, String) -> Void)?
    var onManualDisclosureToggle: ((Bool) -> Void)?

    init(
        store: OrbitIosStore,
        scopedHostId: String? = nil,
        scopedAgentId: String? = nil,
        scopedCwd: String? = nil,
        allowRewind: Bool = true,
        allowInterrupt: Bool = true,
        allowFork: Bool = true,
        onQuoteReply: ((String, String) -> Void)? = nil,
        onOpenFile: ((String?, Int?, Int?) -> Void)? = nil,
        onOpenDiff: ((String?) -> Void)? = nil,
        onOpenDirectImage: ((String, String, String) -> Void)? = nil,
        onNavigateAgent: ((String, String) -> Void)? = nil,
        onManualDisclosureToggle: ((Bool) -> Void)? = nil
    ) {
        self.store = store
        self.scopedHostId = scopedHostId
        self.scopedAgentId = scopedAgentId
        self.scopedCwd = scopedCwd
        self.allowRewind = allowRewind
        self.allowInterrupt = allowInterrupt
        self.allowFork = allowFork
        self.onQuoteReply = onQuoteReply
        self.onOpenFile = onOpenFile
        self.onOpenDiff = onOpenDiff
        self.onOpenDirectImage = onOpenDirectImage
        self.onNavigateAgent = onNavigateAgent
        self.onManualDisclosureToggle = onManualDisclosureToggle
    }

    func notifyManualDisclosureToggle(expanding: Bool) {
        onManualDisclosureToggle?(expanding)
    }

    func rebindStoreIfNeeded(_ store: OrbitIosStore) {
        if self.store !== store {
            self.store = store
        }
    }

    var currentTargetScope: (hostId: String?, agentId: String?) {
        (scopedHostId ?? store?.selectedHostId, scopedAgentId ?? store?.selectedAgentId)
    }

    func matchesScope(hostId: String?, agentId: String?) -> Bool {
        let active = currentTargetScope
        return OrbitStageDisclosureScrollLogic.rewindScopeMatches(
            requestHostId: hostId,
            requestAgentId: agentId,
            activeHostId: active.hostId,
            activeAgentId: active.agentId
        )
    }

    func hapticLight() {
        if let store {
            store.hapticLight()
        } else {
            OrbitHaptics.trigger(.light)
        }
    }

    var canFork: Bool {
        guard allowFork, let store else { return false }
        guard let targetHost = scopedHostId ?? store.selectedHostId,
              let targetAgent = scopedAgentId ?? store.selectedAgentId,
              !targetHost.isEmpty,
              !targetAgent.isEmpty else {
            return false
        }
        if let detail = store.detail(forHostId: targetHost),
           let card = detail.agents.first(where: { $0.agentId == targetAgent })
            ?? detail.archivedAgents.first(where: { $0.agentId == targetAgent }) {
            return !card.isPersonalRouter
        }
        if targetHost == store.selectedHostId && targetAgent == store.selectedAgentId {
            return !store.isActiveAgentPersonalAgent
        }
        return true
    }

    var isActiveCwdGitRepo: Bool {
        store?.isActiveFolderGitRepo(hostId: scopedHostId, cwd: activeCwd) ?? false
    }

    func forkConversation(upToSeq: UInt64?, worktree: Bool) {
        guard allowFork, let store else { return }
        let targetHost = scopedHostId ?? store.selectedHostId
        let targetAgent = scopedAgentId ?? store.selectedAgentId
        guard let hostId = targetHost, let agentId = targetAgent else { return }
        Task { @MainActor in
            _ = await store.forkAgentScoped(
                hostId: hostId,
                agentId: agentId,
                upToSeq: upToSeq,
                worktree: worktree
            )
        }
    }

    func copyPromptText(_ text: String) { store?.copyPromptText(text) }
    func copyAssistantReply(_ text: String) { store?.copyAssistantReply(text) }
    func quoteAssistantReply(turnKey: String, text: String) {
        if let onQuoteReply {
            onQuoteReply(turnKey, text)
            return
        }
        store?.quoteAssistantReply(turnKey: turnKey, text: text)
    }
    func rewindAgent(toBeforeSeq seq: UInt64, restoreFiles: Bool) {
        guard allowRewind, let store else { return }
        let effectiveHostId = scopedHostId ?? store.selectedHostId
        let effectiveAgentId = scopedAgentId ?? store.selectedAgentId
        store.rewindAgent(
            toBeforeSeq: seq,
            restoreFiles: restoreFiles,
            hostId: effectiveHostId,
            agentId: effectiveAgentId
        )
    }
    func rewindAgent(
        toBeforeSeq seq: UInt64,
        restoreFiles: Bool,
        originalPromptText: String?,
        expectedHostId: String? = nil,
        expectedAgentId: String? = nil
    ) {
        guard allowRewind, let store else { return }
        if expectedHostId != nil || expectedAgentId != nil {
            guard matchesScope(hostId: expectedHostId, agentId: expectedAgentId) else { return }
        }
        let effectiveHostId = expectedHostId ?? scopedHostId ?? store.selectedHostId
        let effectiveAgentId = expectedAgentId ?? scopedAgentId ?? store.selectedAgentId
        if let raw = originalPromptText,
           effectiveHostId == store.selectedHostId,
           effectiveAgentId == store.selectedAgentId {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                store.composerText = clean
            }
        }
        store.rewindAgent(
            toBeforeSeq: seq,
            restoreFiles: restoreFiles,
            hostId: effectiveHostId,
            agentId: effectiveAgentId
        )
    }
    func previewRewindAgent(
        toSeq seq: UInt64,
        expectedHostId: String? = nil,
        expectedAgentId: String? = nil
    ) async -> OrbitScopedOutcome<FfiRewindPreview> {
        guard let store else { return .failure("Store unavailable") }
        if expectedHostId != nil || expectedAgentId != nil {
            guard matchesScope(hostId: expectedHostId, agentId: expectedAgentId) else { return .stale }
        }
        let effectiveHostId = expectedHostId ?? scopedHostId ?? store.selectedHostId
        let effectiveAgentId = expectedAgentId ?? scopedAgentId ?? store.selectedAgentId
        return await store.previewRewindAgentParity(
            hostId: effectiveHostId,
            agentId: effectiveAgentId,
            toSeq: seq
        )
    }
    func readWorkspaceFile(hostId: String, cwd: String, path: String) async -> FfiWorkspaceFile? {
        guard let store else { return nil }
        let outcome = await store.readWorkspaceFileChunk(hostId: hostId, cwd: cwd, path: path)
        return outcome.value
    }
    func interruptAgentAndContinue() {
        guard allowInterrupt else { return }
        store?.interruptAgentAndContinue(hostId: scopedHostId, agentId: scopedAgentId)
    }
    func openGitDiff(focusFilePath: String? = nil) {
        if let rawPath = focusFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPath.isEmpty,
           OrbitPathLogic.isDirectImagePreviewPath(rawPath),
           let onOpenDirectImage,
           let host = currentHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(rawPath, rootCwd: activeCwd)
            onOpenDirectImage(host, activeCwd, resolved)
            return
        }
        if let onOpenDiff {
            onOpenDiff(focusFilePath)
            return
        }
        store?.openGitDiff(focusFilePath: focusFilePath)
    }
    var activeCwd: String {
        if let scopedCwd {
            let trimmed = scopedCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return scopedCwd
            }
            if let scopedHostId,
               !scopedHostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               scopedHostId != store?.selectedHostId {
                return ""
            }
        }
        return store?.activeCwd ?? ""
    }

    func openWorkspaceFiles(
        initialPath: String? = nil,
        line: Int? = nil,
        endLine: Int? = nil,
        forceFileViewer: Bool = false
    ) {
        if !forceFileViewer,
           line == nil,
           let rawPath = initialPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPath.isEmpty,
           OrbitPathLogic.isDirectImagePreviewPath(rawPath),
           let onOpenDirectImage,
           let host = currentHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(rawPath, rootCwd: activeCwd)
            onOpenDirectImage(host, activeCwd, resolved)
            return
        }
        if let onOpenFile {
            onOpenFile(initialPath, line, endLine)
            return
        }
        store?.openWorkspaceFiles(
            initialPath: initialPath,
            line: line,
            endLine: endLine,
            hostId: scopedHostId,
            rootCwd: scopedCwd,
            forceFileViewer: forceFileViewer
        )
    }
    func describeTool(_ item: FfiTimelineItem) -> FfiToolStepDescriptor? {
        store?.describeTool(item, cwd: activeCwd)
    }
    func refreshPasteboardAvailability() { store?.refreshPasteboardAvailability() }
    func showToast(_ message: String, isWarning: Bool = false) {
        store?.showToast(message, isWarning: isWarning)
    }
    func selectAgent(_ agentId: String) {
        if let hid = scopedHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty {
            openSourceAgent(hid, agentId)
            return
        }
        store?.selectAgent(agentId)
    }
    func openSourceAgent(_ hostId: String, _ agentId: String) {
        if let onNavigateAgent {
            onNavigateAgent(hostId, agentId)
            return
        }
        store?.selectAgent(hostId: hostId, agentId: agentId)
    }
    var currentAgentId: String? {
        scopedAgentId ?? store?.selectedAgentId
    }
    var currentHostId: String? {
        scopedHostId ?? store?.selectedHostId
    }
    static func resolveDirectiveSourceTitle(
        store: OrbitIosStore?,
        hostId: String?,
        agentId: String?,
        explicitTitle: String?
    ) -> String? {
        let trimmedExplicit = explicitTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if OrbitSubagentDisplayLogic.isPersonalAgentSourceTitle(trimmedExplicit) {
            return OrbitL10n.tr("Personal Agent")
        }
        if let store, let rawAid = agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAid.isEmpty {
            let preferredHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let lookup: (FfiHostDetail?) -> FfiAgentCard? = { detail in
                guard let detail else { return nil }
                return detail.agents.first(where: { $0.agentId == rawAid })
                    ?? detail.archivedAgents.first(where: { $0.agentId == rawAid })
            }
            var card: FfiAgentCard? = nil
            if let ph = preferredHost, !ph.isEmpty {
                card = lookup(store.detail(forHostId: ph))
            }
            if card == nil {
                for host in store.hosts {
                    if let found = lookup(store.detail(forHostId: host.hostId)) {
                        card = found
                        break
                    }
                }
            }
            if let card {
                if card.isPersonalRouter {
                    return OrbitL10n.tr("Personal Agent")
                }
                if let trimmedExplicit, !trimmedExplicit.isEmpty {
                    return trimmedExplicit
                }
                let rawHandle = card.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let cleanHandle = rawHandle.drop { $0 == "@" }
                if !cleanHandle.isEmpty {
                    return "@\(cleanHandle)"
                }
                let liveTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !liveTitle.isEmpty {
                    return liveTitle
                }
            }
        }
        if let trimmedExplicit, !trimmedExplicit.isEmpty {
            return trimmedExplicit
        }
        return nil
    }
    func resolveDirectiveSourceTitle(
        hostId: String?,
        agentId: String?,
        explicitTitle: String?
    ) -> String? {
        Self.resolveDirectiveSourceTitle(
            store: store,
            hostId: hostId ?? currentHostId,
            agentId: agentId,
            explicitTitle: explicitTitle
        )
    }
    static func resolveNavigableSourceTarget(
        store: OrbitIosStore?,
        sourceHostId: String?,
        sourceAgentId: String?,
        selectedHostId: String?,
        currentAgentId: String?
    ) -> (hostId: String, agentId: String)? {
        guard let aid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !aid.isEmpty else {
            return nil
        }
        let cleanSelectedHost = (selectedHostId ?? store?.selectedHostId)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSourceHost = sourceHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost: String
        if let sh = cleanSourceHost, !sh.isEmpty {
            if let store {
                guard sh == cleanSelectedHost || store.hosts.contains(where: { $0.hostId == sh }) else {
                    return nil
                }
            } else if sh != cleanSelectedHost {
                return nil
            }
            resolvedHost = sh
        } else if let sel = cleanSelectedHost, !sel.isEmpty {
            resolvedHost = sel
        } else {
            return nil
        }
        let cleanCurrentAgent = (currentAgentId ?? store?.selectedAgentId)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if aid == cleanCurrentAgent && (cleanSelectedHost == nil || cleanSelectedHost == resolvedHost) {
            return nil
        }
        if let detail = store?.detail(forHostId: resolvedHost) {
            if let live = detail.agents.first(where: { $0.agentId == aid }) {
                if live.archivedAtRfc3339 != nil { return nil }
            } else if detail.archivedAgents.contains(where: { $0.agentId == aid }) {
                return nil
            }
        }
        return (resolvedHost, aid)
    }
    func resolveNavigableSourceTarget(
        sourceHostId: String?,
        sourceAgentId: String?,
        selectedHostId: String?
    ) -> (hostId: String, agentId: String)? {
        Self.resolveNavigableSourceTarget(
            store: store,
            sourceHostId: sourceHostId,
            sourceAgentId: sourceAgentId,
            selectedHostId: selectedHostId ?? currentHostId,
            currentAgentId: currentAgentId
        )
    }
    func isChildPermissionStillLive(
        _ context: FfiPermissionCheckpointRef,
        fallbackHostId: String?
    ) -> Bool {
        guard let store else { return false }
        if store.resolvedChildDecisionsByRequestId[context.permissionRequestId] != nil {
            return false
        }
        let host = (context.childHostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? (context.childHostId ?? "")
            : (fallbackHostId ?? currentHostId ?? "")
        let targetId = "\(host)::\(context.childAgentId)::\(context.permissionRequestId)"
        return store.globalPendingDecisions.contains { !$0.isQuestion && $0.id == targetId }
    }
    func resolveChildPermission(
        childHostId: String?,
        childAgentId: String,
        requestId: String,
        decision: String
    ) {
        let effectiveChildHost = (childHostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? childHostId
            : scopedHostId
        store?.resolveChildPermission(
            childHostId: effectiveChildHost,
            childAgentId: childAgentId,
            requestId: requestId,
            decision: decision
        )
    }
    func resolveChildPermissionAsync(
        childHostId: String?,
        childAgentId: String,
        requestId: String,
        decision: String
    ) async -> Bool {
        guard let store else { return false }
        let effectiveChildHost = (childHostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? childHostId
            : scopedHostId
        return await store.resolveChildPermissionAsync(
            hostId: effectiveChildHost,
            agentId: childAgentId,
            requestId: requestId,
            decision: decision
        )
    }
}

// MARK: - Rewind Preview Confirmation Dialog (H-15)

struct OrbitRewindRequest: Identifiable, Equatable {
    let hostId: String?
    let agentId: String?
    let seq: UInt64
    let promptText: String

    var id: String { "\(hostId ?? "")::\(agentId ?? "")::\(seq)::\(promptText.hashValue)" }
}

struct OrbitRewindConfirmationModifier: ViewModifier {
    @Binding var request: OrbitRewindRequest?
    let actions: StageTurnActions

    @State private var preview: FfiRewindPreview? = nil
    @State private var isLoadingPreview: Bool = false
    @State private var previewFailed: Bool = false

    private var isDialogPresented: Binding<Bool> {
        Binding(
            get: { request != nil },
            set: { presented in
                if !presented {
                    request = nil
                    preview = nil
                    isLoadingPreview = false
                    previewFailed = false
                }
            }
        )
    }

    private var affectedFileCount: Int {
        preview?.files.count ?? 0
    }

    private var canRestoreFiles: Bool {
        guard let preview else { return false }
        return !preview.files.isEmpty || preview.checkpointKind != .none
    }

    private var dialogMessage: String {
        if isLoadingPreview && preview == nil {
            return OrbitL10n.tr("Checking affected files… Messages after this turn will be removed and your prompt will return to the composer.")
        }
        if let preview {
            if !preview.files.isEmpty {
                let conflictNote: String = {
                    if preview.externalConflicts.isEmpty { return "" }
                    if preview.externalConflicts.count == 1 {
                        return " " + OrbitL10n.tr("(1 external file conflict detected.)")
                    }
                    return " " + OrbitL10n.fmt("(%d external file conflicts detected.)", preview.externalConflicts.count)
                }()
                if preview.files.count == 1 {
                    return OrbitL10n.tr("1 changed file can be restored. Messages after this turn will be removed and your prompt will return to the composer.") + conflictNote
                }
                return OrbitL10n.fmt("%d changed files can be restored. Messages after this turn will be removed and your prompt will return to the composer.", preview.files.count) + conflictNote
            }
            return OrbitL10n.tr("No workspace file changes to restore. Messages after this turn will be removed and your prompt will return to the composer.")
        }
        if previewFailed {
            return OrbitL10n.tr("Could not inspect file checkpoints. You can still undo messages only, and your prompt will return to the composer.")
        }
        return OrbitL10n.tr("Messages after this turn will be removed and your prompt will return to the composer.")
    }

    private var restoreFilesButtonTitle: String {
        if affectedFileCount == 1 {
            return OrbitL10n.tr("Undo & restore 1 file")
        } else if affectedFileCount > 1 {
            return OrbitL10n.fmt("Undo & restore %d files", affectedFileCount)
        }
        return OrbitL10n.tr("Undo & restore files")
    }

    func body(content: Content) -> some View {
        content
            .task(id: request?.id) {
                guard let current = request else {
                    preview = nil
                    isLoadingPreview = false
                    previewFailed = false
                    return
                }
                guard actions.matchesScope(hostId: current.hostId, agentId: current.agentId) else {
                    request = nil
                    preview = nil
                    isLoadingPreview = false
                    previewFailed = false
                    return
                }
                preview = nil
                previewFailed = false
                isLoadingPreview = true
                let outcome = await actions.previewRewindAgent(
                    toSeq: current.seq,
                    expectedHostId: current.hostId,
                    expectedAgentId: current.agentId
                )
                guard !Task.isCancelled, request?.id == current.id else { return }
                switch outcome {
                case let .success(loaded):
                    preview = loaded
                    previewFailed = false
                case .stale:
                    request = nil
                    preview = nil
                    previewFailed = false
                case .failure:
                    preview = nil
                    previewFailed = true
                }
                isLoadingPreview = false
            }
            .confirmationDialog(
                OrbitL10n.tr("Undo to this message?"),
                isPresented: isDialogPresented,
                titleVisibility: .visible
            ) {
                if let current = request {
                    Button(OrbitL10n.tr("Undo messages")) {
                        actions.rewindAgent(
                            toBeforeSeq: current.seq,
                            restoreFiles: false,
                            originalPromptText: current.promptText,
                            expectedHostId: current.hostId,
                            expectedAgentId: current.agentId
                        )
                        request = nil
                    }
                    if canRestoreFiles {
                        Button(restoreFilesButtonTitle, role: .destructive) {
                            actions.rewindAgent(
                                toBeforeSeq: current.seq,
                                restoreFiles: true,
                                originalPromptText: current.promptText,
                                expectedHostId: current.hostId,
                                expectedAgentId: current.agentId
                            )
                            request = nil
                        }
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    request = nil
                }
            } message: {
                Text(dialogMessage)
            }
    }
}
