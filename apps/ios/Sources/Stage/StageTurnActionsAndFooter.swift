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
        let targetHost = scopedHostId ?? store.selectedHostId
        let targetAgent = scopedAgentId ?? store.selectedAgentId
        guard targetHost != nil, targetAgent != nil else { return false }
        return !store.isActiveAgentPersonalAgent
    }

    var isActiveCwdGitRepo: Bool {
        store?.isActiveFolderGitRepo(hostId: scopedHostId, cwd: activeCwd) ?? false
    }

    func forkConversation(upToSeq: UInt64?, worktree: Bool) {
        guard allowFork, let store else { return }
        let targetHost = scopedHostId ?? store.selectedHostId
        let targetAgent = scopedAgentId ?? store.selectedAgentId
        guard let hostId = targetHost, let agentId = targetAgent else { return }
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.forkAgentRequest(
                    req: FfiForkAgentRequest(
                        hostId: hid,
                        sourceAgentId: agentId,
                        upToSeq: upToSeq,
                        worktree: worktree,
                        branch: nil,
                        baseRef: nil,
                        title: nil,
                        initialPrompt: nil
                    )
                )
            }
            switch outcome {
            case let .success(result):
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(hostId)
                store.selectAgent(hostId: hostId, agentId: result.agent.agentId)
                store.markAgentReadOnCore(hostId: hostId, agentId: result.agent.agentId)
                store.showToast(
                    worktree
                        ? OrbitL10n.tr("Forked in worktree")
                        : OrbitL10n.tr("Forked conversation")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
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
    func showToast(_ message: String) { store?.showToast(message) }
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

// MARK: - Compaction / Wakeup Divider

struct CompactionDividerView: View, Equatable {
    let label: String
    var icon: String = OrbitStageParityLogic.compactionSymbol

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: CompactionDividerView, rhs: CompactionDividerView) -> Bool {
        lhs.label == rhs.label && lhs.icon == rhs.icon
    }

    var body: some View {
        let resolvedLabel = label.isEmpty ? OrbitL10n.tr("Context compacted") : label
        HStack(spacing: 10) {
            OrbitHairline()
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .opacity(0.75)
                    .accessibilityHidden(true)
                Text(resolvedLabel)
                    .font(OrbitTypography.meta(.regular))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .foregroundStyle(palette.fgMuted)
            .layoutPriority(1)
            OrbitHairline()
        }
        .padding(.vertical, OrbitSpacing.sm)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(resolvedLabel)
    }
}

// MARK: - Single-Thought Direct Body (1-Tap Expand Parity, H-17)

struct SingleThoughtDirectBodyView: View, Equatable {
    let text: String

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: SingleThoughtDirectBodyView, rhs: SingleThoughtDirectBodyView) -> Bool {
        lhs.text == rhs.text
    }

    var body: some View {
        let cleanBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanBody.isEmpty {
            let bodyKey = ThinkingRenderCache.cacheKey(
                for: cleanBody,
                isDark: palette.isDark,
                dynamicTypeSize: dynamicTypeSize
            )
            let bodyAttr = ThinkingRenderCache.attributedString(
                for: cleanBody,
                isDark: palette.isDark,
                dynamicTypeSize: dynamicTypeSize,
                foregroundColor: UIColor(palette.fgSecondary)
            )
            OrbitSelectableTextView(
                attributedText: bodyAttr,
                stretchesToProposedWidth: true,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                cacheKey: bodyKey
            )
            .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                OrbitHairline(axis: .vertical)
                    .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                    .padding(.vertical, 4)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Quiet Turn Footer (Settled Icon Actions + Timestamp — Hidden While Active to Match Desktop)

struct TurnFooterView: View {
    let isTurnActive: Bool
    let startedAtMs: Int64?
    let completedAtMs: Int64?
    var turnDurationMs: Int64? = nil
    var workDurationMs: Int64? = nil
    var thoughtDurationMs: Int64? = nil
    let replyText: String?
    var isGitRepo: Bool = false
    var isForkFromEarlierTurn: Bool = false
    let onCopy: (String) -> Void
    var onQuote: ((String) -> Void)? = nil
    var onFork: ((_ worktree: Bool) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var hasSettledContent: Bool {
        replyText != nil || completedAtMs != nil
    }

    private var hasLeadingActionButtons: Bool {
        replyText != nil || onFork != nil
    }

    private var compactDurationBadge: String? {
        if let total = turnDurationMs, total > 0 {
            return total >= 1_000
                ? OrbitFormatters.formatStageDuration(total)
                : OrbitFormatters.formatDurationCompact(UInt64(total))
        }
        let work = max(0, workDurationMs ?? 0)
        let thought = max(0, thoughtDurationMs ?? 0)
        let sum = work + thought
        if sum > 0 {
            return sum >= 1_000
                ? OrbitFormatters.formatStageDuration(sum)
                : OrbitFormatters.formatDurationCompact(UInt64(sum))
        }
        return nil
    }

    private func triggerCopy(_ reply: String) {
        onCopy(reply)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
        }
    }

    var body: some View {
        // Desktop parity (`TurnFooter` in `stream-stage.tsx`):
        // Never render a bottom `• MM:SS` pending footer while a turn is active;
        // live elapsed duration is shown inline inside the active step disclosure instead.
        if !isTurnActive && hasSettledContent {
            HStack(spacing: 0) {
                if let reply = replyText {
                    Button {
                        triggerCopy(reply)
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgSecondary.opacity(0.78))
                            .orbitSymbolReplaceTransition()
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Reply") : OrbitL10n.tr("Copy Assistant Reply"))

                    if let onQuote {
                        Button {
                            onQuote(reply)
                        } label: {
                            Image(systemName: "text.quote")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Quote Reply into Composer"))
                    }
                }

                if let onFork {
                    let forkTitle = isForkFromEarlierTurn
                        ? OrbitL10n.tr("Fork from Here")
                        : OrbitL10n.tr("Fork")
                    if isGitRepo {
                        Menu {
                            Section(forkTitle) {
                                Button {
                                    onFork(false)
                                } label: {
                                    Label(OrbitL10n.tr("Fork"), systemImage: "arrow.triangle.branch")
                                }
                                Button {
                                    onFork(true)
                                } label: {
                                    Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "folder.badge.plus")
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(forkTitle)
                    } else {
                        Button {
                            onFork(false)
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(forkTitle)
                    }
                }

                if let completedMs = completedAtMs {
                    RelativeTimestampText(timestampMs: completedMs)
                        .padding(.leading, hasLeadingActionButtons ? 2 : 0)
                }

                if let dur = compactDurationBadge {
                    Text(completedAtMs != nil ? "· \(dur)" : dur)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.leading, completedAtMs != nil ? 4 : (hasLeadingActionButtons ? 2 : 0))
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, hasLeadingActionButtons ? -14 : 0)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .onDisappear {
                copyResetTask?.cancel()
                copyResetTask = nil
            }
        }
    }
}

struct InlineLiveElapsedText: View {
    let startedAtMs: Int64?
    var latestActivityMs: Int64? = nil
    var isHostOnline: Bool = true
    var showIdleHint: Bool = false

    @Environment(\.orbitPalette) private var palette
    @State private var fallbackStartDate = Date()

    var body: some View {
        let startDate = startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? fallbackStartDate

        TimelineView(.periodic(from: .now, by: 1)) { context in
            let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince1970)
            let elapsedMs = max(0, OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince(startDate)))
            let compact = elapsedMs >= 1000
                ? OrbitFormatters.formatStageDuration(elapsedMs)
                : nil
            let idleMs = latestActivityMs.map { max(0, nowMs - $0) } ?? 0

            HStack(spacing: 6) {
                if let compact {
                    Text(compact)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if !isHostOnline {
                    Text("· \(OrbitL10n.tr("Offline"))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.warning)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if showIdleHint && idleMs >= 25_000 {
                    Text("· \(OrbitL10n.tr("waiting for response"))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.85))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }
}

struct InlineCompactingActivityView: View {
    let startedAtMs: Int64?
    var isHostOnline: Bool = true

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.compactionSymbol,
                isActive: true,
                color: palette.fgSecondary
            )
            .frame(width: 16, alignment: .center)
            Text(OrbitL10n.tr("Compacting context…"))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            InlineLiveElapsedText(
                startedAtMs: startedAtMs,
                latestActivityMs: nil,
                isHostOnline: isHostOnline
            )
            .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct InlineTrailingActivityView: View {
    let label: String
    let startedAtMs: Int64?
    var isHostOnline: Bool = true

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.thinkingSymbol,
                isActive: true,
                color: palette.fgSecondary
            )
            .frame(width: 16, alignment: .center)
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            InlineLiveElapsedText(
                startedAtMs: startedAtMs,
                latestActivityMs: nil,
                isHostOnline: isHostOnline
            )
            .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct RelativeTimestampText: View {
    let timestampMs: Int64

    @Environment(\.orbitPalette) private var palette
    @State private var expiredPastOneHour = false

    /// Shared epoch origin so every visible timestamp ticks in a single coalesced 30s frame.
    private static let alignedEpoch = Date(timeIntervalSince1970: 0)

    private var needsLiveRefresh: Bool {
        guard !expiredPastOneHour else { return false }
        let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: Date().timeIntervalSince1970)
        return (nowMs - timestampMs) < 3_600_000
    }

    var body: some View {
        if needsLiveRefresh {
            TimelineView(.periodic(from: Self.alignedEpoch, by: 30)) { context in
                let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince1970)
                Text(OrbitFormatters.relativeTimeLabel(timestampMs: timestampMs, nowMs: nowMs))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary.opacity(0.78))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: nowMs - timestampMs >= 3_600_000) { _, passed in
                        if passed && !expiredPastOneHour {
                            expiredPastOneHour = true
                        }
                    }
            }
        } else {
            Text(OrbitFormatters.relativeTimeLabel(timestampMs: timestampMs))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Turn-End Aggregated Diff Pill (`Edited foo.rs +12 -4 Review ›` / `N files changed`)

struct TurnChangesBarView: View, Equatable {
    let diffs: [FfiTurnFileDiffSummary]
    let cwd: String
    let onOpenDiff: (String?) -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: TurnChangesBarView, rhs: TurnChangesBarView) -> Bool {
        lhs.cwd == rhs.cwd && lhs.diffs == rhs.diffs
    }

    var body: some View {
        let primaryPath = diffs.first?.path
        let totalAdd = diffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.additions) }
        let totalDel = diffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.deletions) }

        let iconName: String = {
            if diffs.count == 1, let p = primaryPath {
                return OrbitFormatters.semanticFileIcon(for: OrbitFormatters.shortPath(p))
            }
            return "chevron.left.forwardslash.chevron.right"
        }()

        let titleLabel: String = {
            if diffs.count == 1, let p = primaryPath {
                return OrbitL10n.fmt("Edited %@", OrbitFormatters.stripWorkspacePrefix(p, cwd: cwd))
            }
            return OrbitL10n.fmt("%d files changed", diffs.count)
        }()

        let a11ySummary: String = {
            var parts = [titleLabel]
            if totalAdd > 0 { parts.append("+\(totalAdd)") }
            if totalDel > 0 { parts.append("-\(totalDel)") }
            parts.append(OrbitL10n.tr("overview.review", defaultValue: "Review"))
            return parts.joined(separator: ", ")
        }()

        Button {
            onOpenDiff(primaryPath)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)

                Text(titleLabel)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()

                if totalAdd > 0 || totalDel > 0 {
                    HStack(spacing: 4) {
                        if totalAdd > 0 {
                            Text("+\(totalAdd)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.added)
                                .monospacedDigit()
                        }
                        if totalDel > 0 {
                            Text("-\(totalDel)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.removed)
                                .monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }

                HStack(spacing: 3) {
                    Text(OrbitL10n.tr("overview.review", defaultValue: "Review"))
                        .font(OrbitTypography.meta(.regular))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(palette.isDark ? palette.elevated : palette.canvas)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11ySummary)
    }
}
