import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import SwiftUI

// MARK: - Scope-Isolated `/btw` Side Question Workbench Pane (*Orbital Quiet Precision*)

struct OrbitMacSideQuestionWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var threadKey: String? = nil
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @Environment(\.colorScheme) var colorScheme
    @State var expandedTraceByEntryKey: [String: Bool] = [:]
    @State var composerFocusNonce: Int = 1
    @State var isRefreshingSnapshot: Bool = false
    @State var pendingForceFreshForkByThreadKey: [String: Bool] = [:]
    @State var isPinnedToBottom: Bool = true
    @State var scrollViewportHeight: CGFloat = 0

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        threadKey: String? = nil,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.threadKey = threadKey
        self.tab = tab
        self.paneSlot = paneSlot
    }

    var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var resolvedThreadKey: String {
        let candidate = (tab?.threadKey ?? threadKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return candidate.isEmpty ? "default" : candidate
    }

    func resolvedProviderAndModel(
        scope: OrbitInspectorTabScopeContext,
        storageKey: String,
        meta: OrbitSideQuestionThreadMeta?
    ) -> (providerKind: FfiProviderKind?, providerLabel: String, modelLabel: String) {
        let override = store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
        let matchesActiveHost = scope.matchesActiveStoreHost(store)
        let scopedAgent: FfiAgentCard? = {
            if !scope.agentId.isEmpty, !scope.hostId.isEmpty {
                if let hostAgent = store.fleet.hostDetailsById[scope.hostId]?.agents.first(where: { $0.agentId == scope.agentId }) {
                    return hostAgent
                }
                if let sessionScope = scope.sessionScope,
                   let stageCard = store.stagePool.existingStore(for: sessionScope)?.agentCard
                {
                    return stageCard
                }
                if scope.hostId == store.activeScope?.hostId && scope.agentId == store.activeScope?.agentId {
                    return store.activeAgent
                }
                return nil
            }
            return matchesActiveHost ? store.activeAgent : nil
        }()

        let fallbackComposerProvider: FfiProviderKind? = matchesActiveHost ? store.effectiveComposerProvider : nil
        let fallbackComposerModel: String? = matchesActiveHost
            ? store.effectiveComposerModelId?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        if let override, !override.isInherit {
            let provSlug = override.provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parsedKind = OrbitStageFailoverLogic.parseProviderKind(from: provSlug)
                ?? scopedAgent?.provider
                ?? fallbackComposerProvider
            let provLabel: String = {
                if !provSlug.isEmpty {
                    return OrbitStageFailoverLogic.displayProviderLabel(for: provSlug)
                }
                if let parsedKind {
                    return OrbitMacComposerLogic.providerDisplayName(parsedKind)
                }
                return OrbitL10n.tr("Session")
            }()
            let modelLabel: String = {
                if let explicit = override.model?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                    return explicit
                }
                return OrbitL10n.tr("Default")
            }()
            return (parsedKind, provLabel, modelLabel)
        }

        let providerKind: FfiProviderKind? = {
            if let raw = meta?.effectiveProvider, let parsed = OrbitStageFailoverLogic.parseProviderKind(from: raw) {
                return parsed
            }
            return scopedAgent?.provider ?? fallbackComposerProvider
        }()
        let providerLabel: String = {
            if let raw = meta?.effectiveProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return OrbitStageFailoverLogic.displayProviderLabel(for: raw)
            }
            if let kind = providerKind {
                return OrbitMacComposerLogic.providerDisplayName(kind)
            }
            return OrbitL10n.tr("Session")
        }()
        let modelLabel: String = {
            if let raw = meta?.effectiveModel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            if let agentModel = scopedAgent?.model?.trimmingCharacters(in: .whitespacesAndNewlines), !agentModel.isEmpty {
                return agentModel
            }
            if let composerModel = fallbackComposerModel, !composerModel.isEmpty {
                return composerModel
            }
            return OrbitL10n.tr("Default")
        }()
        return (providerKind, providerLabel, modelLabel)
    }

    func resolveTurnTraceSteps(
        for msg: OrbitSideQuestionMessage,
        isLatestAssistant: Bool,
        isThreadStreaming: Bool,
        threadStorageKey: String
    ) -> [OrbitSideQuestionTraceStep] {
        let entryKey = msg.entryId ?? msg.id
        let liveByEntry = store.ui.sideQuestionStepsByEntryId[entryKey]
            ?? store.sideQuestionSteps(forEntryId: entryKey, threadStorageKey: nil)
        if !liveByEntry.isEmpty && liveByEntry.count >= msg.steps.count {
            return liveByEntry
        }
        if !msg.steps.isEmpty {
            return msg.steps
        }
        if isLatestAssistant && isThreadStreaming {
            return store.ui.sideQuestionStepsByThreadKey[threadStorageKey] ?? []
        }
        return []
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = scopeContext
        let hostId = scope.hostId
        let agentId = scope.agentId
        let tKey = resolvedThreadKey
        let key = store.sideQuestionStorageKey(hostId: hostId, agentId: agentId, threadKey: tKey)
        let messages = store.ui.sideQuestionsByThreadKey[key] ?? []
        let threadTraceSteps = store.ui.sideQuestionStepsByThreadKey[key] ?? []
        let isStreaming = store.ui.sideQuestionStreamingByThreadKey[key] ?? false
        let writeBlockedReason = store.ui.sideQuestionWriteBlockedByThreadKey[key]
        let meta = store.workbench.sideQuestionMetaByThreadKey[key]
        let isPendingFreshFork = pendingForceFreshForkByThreadKey[key] ?? false
        let promotePromptText = messages.last(where: { $0.isUser })?.text
            ?? messages.last(where: { !$0.isUser && !$0.text.isEmpty })?.text
        let latestAssistantId = messages.last(where: { !$0.isUser })?.id
        let latestAssistantMsg = messages.last(where: { !$0.isUser })
        let latestAssistantBlockedReason: String? = {
            guard let msg = latestAssistantMsg else { return nil }
            if let direct = msg.writeBlockedReason, !direct.isEmpty { return direct }
            if let eid = msg.entryId, let byEntry = store.ui.sideQuestionWriteBlockedByEntryId[eid], !byEntry.isEmpty {
                return byEntry
            }
            return store.ui.sideQuestionWriteBlockedByEntryId[msg.id]
        }()
        let scopedStageStore: OrbitStageStore? = {
            if let sessionScope = scope.sessionScope,
               let existing = store.stagePool.existingStore(for: sessionScope)
            {
                return existing
            }
            if scope.hostId == store.activeScope?.hostId && scope.agentId == store.activeScope?.agentId {
                return store.activeStageStore
            }
            return nil
        }()
        let scopedRecentFiles = Array((scopedStageStore?.insights?.touchedFiles ?? []).prefix(5))
        let hasAssistantBubbleForInFlightTurn: Bool = {
            guard let last = messages.last else { return false }
            return !last.isUser
        }()

        VStack(spacing: 0) {
            paneHeader(
                palette: palette,
                scope: scope,
                hostId: hostId,
                agentId: agentId,
                threadKey: tKey,
                storageKey: key,
                meta: meta,
                messages: messages,
                isStreaming: isStreaming,
                isPendingFreshFork: isPendingFreshFork,
                promotePromptText: promotePromptText
            )

            if let blocked = writeBlockedReason,
               !blocked.isEmpty,
               (latestAssistantBlockedReason?.isEmpty ?? true)
            {
                writeBlockedRecoveryBanner(
                    reason: blocked,
                    palette: palette,
                    hostId: hostId,
                    agentId: agentId,
                    threadKey: tKey,
                    initialPrompt: promotePromptText ?? blocked
                )
                OrbitMacHairline()
            }

            sideQuestionTranscriptScrollView(
                palette: palette,
                scope: scope,
                scopedStageStore: scopedStageStore,
                hostId: hostId,
                agentId: agentId,
                threadKey: tKey,
                storageKey: key,
                messages: messages,
                threadTraceSteps: threadTraceSteps,
                isStreaming: isStreaming,
                writeBlockedReason: writeBlockedReason,
                promotePromptText: promotePromptText,
                latestAssistantId: latestAssistantId,
                hasAssistantBubbleForInFlightTurn: hasAssistantBubbleForInFlightTurn
            )

            OrbitMacHairline()

            OrbitSideQuestionRichComposerView(
                store: store,
                palette: palette,
                hostId: hostId,
                scopeMatchesActiveHost: scope.matchesActiveStoreHost(store),
                validCwd: scope.validCwd,
                storageKey: key,
                recentSessionFiles: scopedRecentFiles,
                isBusy: isStreaming,
                sendOnEnter: preferences.sendOnEnter,
                fontSize: 13,
                focusNonce: composerFocusNonce,
                onSubmit: { question in
                    isPinnedToBottom = true
                    submitSideQuestion(
                        question: question,
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: tKey,
                        storageKey: key
                    )
                },
                onStop: {
                    store.cancelSideQuestionScoped(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: tKey
                    )
                }
            )
            .id(key)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.drawer)
        }
        .onAppear {
            composerFocusNonce &+= 1
        }
        .onChange(of: key) { _, _ in
            isPinnedToBottom = true
            composerFocusNonce &+= 1
        }
        .onChange(of: tab?.id) { _, _ in
            composerFocusNonce &+= 1
        }
        .onChange(of: tab?.focusNonce ?? 0) { _, _ in
            composerFocusNonce &+= 1
        }
        .task(id: "warm::\(hostId)::\(agentId)") {
            guard !hostId.isEmpty else { return }
            await store.warmSideQuestionSession(hostId: hostId, agentId: agentId)
        }
        .task(id: "load::\(hostId)::\(agentId)::\(tKey)") {
            guard !hostId.isEmpty else { return }
            await store.loadSideQuestionThread(
                hostId: hostId,
                agentId: agentId,
                threadKey: tKey
            )
        }
    }

    // MARK: - Single 36pt Quiet Header (320pt Narrow-Safe via `ViewThatFits`)

    @ViewBuilder
    private func paneHeader(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        hostId: String,
        agentId: String,
        threadKey: String,
        storageKey: String,
        meta: OrbitSideQuestionThreadMeta?,
        messages: [OrbitSideQuestionMessage],
        isStreaming: Bool,
        isPendingFreshFork: Bool,
        promotePromptText: String?
    ) -> some View {
        let resolved = resolvedProviderAndModel(scope: scope, storageKey: storageKey, meta: meta)
        let isWarm = meta?.warm == true
        let behind = meta?.behindEvents ?? 0

        OrbitInspectorPaneHeader(palette: palette) {
            if let providerKind = resolved.providerKind {
                OrbitProviderIcon(provider: providerKind, size: 13)
            } else {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }

            Text("\(resolved.providerLabel) · \(resolved.modelLabel)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(0)

            if behind > 0 && !isPendingFreshFork {
                Button {
                    refreshSideQuestionContext(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey,
                        storageKey: storageKey
                    )
                } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 5, height: 5)
                            Text(behind == 1 ? OrbitL10n.tr("1 new · Sync") : OrbitL10n.fmt("%llu new · Sync", behind))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        HStack(spacing: 4) {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 5, height: 5)
                            Text("+\(behind)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.warning.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(isRefreshingSnapshot || isStreaming)
                .help(OrbitL10n.tr("Sync side session with latest main conversation events"))
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isWarm ? palette.direct : palette.fgFaint)
                            .frame(width: 5, height: 5)
                        Text(
                            isPendingFreshFork
                                ? OrbitL10n.tr("Queued")
                                : (isWarm ? OrbitL10n.tr("Fork") : OrbitL10n.tr("Read-only"))
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                    }
                    Circle()
                        .fill(isWarm ? palette.direct : palette.fgFaint)
                        .frame(width: 6, height: 6)
                }
                .fixedSize()
                .help(
                    isPendingFreshFork
                        ? OrbitL10n.tr("Fresh fork queued")
                        : (isWarm ? OrbitL10n.tr("Warm fork active") : OrbitL10n.tr("Read-only side session"))
                )
            }
        } trailing: {
            if isStreaming {
                OrbitInspectorIconButton(
                    systemName: "stop.fill",
                    help: OrbitL10n.tr("Stop /btw"),
                    tint: palette.danger,
                    palette: palette
                ) {
                    store.cancelSideQuestionScoped(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey
                    )
                }
            } else {
                if !messages.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        splitPromoteMenu(
                            palette: palette,
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            initialPrompt: promotePromptText,
                            prominent: false,
                            compact: false
                        )
                        splitPromoteMenu(
                            palette: palette,
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            initialPrompt: promotePromptText,
                            prominent: false,
                            compact: true
                        )
                    }
                }

                OrbitInspectorIconButton(
                    systemName: "plus",
                    help: OrbitL10n.tr("New /btw Tab"),
                    palette: palette
                ) {
                    openFreshSideQuestionTab(scope: scope)
                }

                Menu {
                    Button {
                        refreshSideQuestionContext(
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            storageKey: storageKey
                        )
                    } label: {
                        Label(OrbitL10n.tr("Sync Latest Main Context"), systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(isRefreshingSnapshot || hostId.isEmpty)

                    Divider()

                    Button(role: .destructive) {
                        Task { @MainActor in
                            pendingForceFreshForkByThreadKey.removeValue(forKey: storageKey)
                            await store.resetSideQuestionThread(
                                hostId: hostId,
                                agentId: agentId,
                                threadKey: threadKey
                            )
                        }
                    } label: {
                        Label(OrbitL10n.tr("Reset Thread"), systemImage: "trash")
                    }
                    .disabled(messages.isEmpty)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Side Question Options"))
            }
        }
    }

    private func openFreshSideQuestionTab(scope: OrbitInspectorTabScopeContext) {
        let freshKey = "btw-\(UUID().uuidString.lowercased().prefix(6))"
        scope.openInspectorTab(
            .sideQuestion,
            title: "/btw",
            threadKey: freshKey,
            store: store
        )
    }

    // MARK: - 1-Click Split Promote Control + Responsive Write-Blocked Recovery Banner

    @ViewBuilder
    func writeBlockedRecoveryBanner(
        reason: String,
        palette: OrbitPalette,
        hostId: String,
        agentId: String,
        threadKey: String,
        initialPrompt: String?,
        inBubble: Bool = false
    ) -> some View {
        let messageRow = HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(OrbitL10n.tr("Read-Only Side Session"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        let actionMenu = splitPromoteMenu(
            palette: palette,
            hostId: hostId,
            agentId: agentId,
            threadKey: threadKey,
            initialPrompt: initialPrompt ?? reason,
            prominent: true,
            compact: false
        )

        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 8) {
                messageRow
                Spacer(minLength: 6)
                actionMenu
            }
            VStack(alignment: .leading, spacing: 8) {
                messageRow
                HStack {
                    Spacer(minLength: 0)
                    actionMenu
                }
            }
        }
        .padding(.horizontal, inBubble ? 10 : 12)
        .padding(.vertical, 8)
        .background(
            palette.warning.opacity(0.11),
            in: RoundedRectangle(cornerRadius: inBubble ? 7 : 0, style: .continuous)
        )
        .overlay {
            if inBubble {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5)
            }
        }
    }

    @ViewBuilder
    func splitPromoteMenu(
        palette: OrbitPalette,
        hostId: String,
        agentId: String,
        threadKey: String,
        initialPrompt: String?,
        prominent: Bool,
        compact: Bool = false
    ) -> some View {
        let fg = prominent ? palette.onPrimary : palette.fgSecondary
        let bg = prominent ? palette.primary : palette.subtleFill

        HStack(spacing: 0) {
            Button {
                Task { @MainActor in
                    await store.promoteSideQuestionToSession(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey,
                        newWorktree: false,
                        initialPrompt: initialPrompt
                    )
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11, weight: prominent ? .semibold : .medium))
                    if !compact {
                        Text(OrbitL10n.tr("Promote"))
                            .font(.system(size: 11, weight: prominent ? .semibold : .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(fg)
                .padding(.leading, compact ? 6 : 7)
                .padding(.trailing, 5)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Promote to Full Session in Same Directory"))

            Rectangle()
                .fill((prominent ? palette.onPrimary : palette.borderDefault).opacity(0.28))
                .frame(width: 0.5, height: 14)

            Menu {
                Button {
                    Task { @MainActor in
                        await store.promoteSideQuestionToSession(
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            newWorktree: false,
                            initialPrompt: initialPrompt
                        )
                    }
                } label: {
                    Label(OrbitL10n.tr("Promote in Same Directory"), systemImage: "folder")
                }

                Button {
                    Task { @MainActor in
                        await store.promoteSideQuestionToSession(
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            newWorktree: true,
                            initialPrompt: initialPrompt
                        )
                    }
                } label: {
                    Label(OrbitL10n.tr("Promote to New Git Worktree"), systemImage: "arrow.triangle.branch")
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(fg)
                    .frame(width: 18, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Promote Options (Same Directory or New Git Worktree)"))
        }
        .background(bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(prominent ? Color.clear : palette.hairline, lineWidth: 0.5)
        )
        .fixedSize()
    }

    func refreshSideQuestionContext(
        hostId: String,
        agentId: String,
        threadKey: String,
        storageKey: String
    ) {
        guard !hostId.isEmpty else { return }
        pendingForceFreshForkByThreadKey[storageKey] = true
        isRefreshingSnapshot = true
        Task { @MainActor in
            defer { isRefreshingSnapshot = false }
            await store.warmSideQuestionSession(hostId: hostId, agentId: agentId)
            await store.loadSideQuestionThread(hostId: hostId, agentId: agentId, threadKey: threadKey)
            store.showToast(OrbitL10n.tr("Synced /btw context snapshot"), style: .info)
        }
    }

    func submitSideQuestion(
        question: String,
        hostId: String,
        agentId: String,
        threadKey: String,
        storageKey: String
    ) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAtts = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        guard !trimmed.isEmpty || !pendingAtts.isEmpty else { return }
        let finalQuestion = trimmed.isEmpty ? OrbitL10n.tr("Analyze the attached context.") : trimmed

        var drainedQuotes: [String] = []
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty
        {
            drainedQuotes.append(legacy)
        }
        if let multi = store.workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey) {
            for q in multi {
                let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && !drainedQuotes.contains(clean) {
                    drainedQuotes.append(clean)
                }
            }
        }
        let drainedAttachments = store.workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey) ?? []
        let modelOverride = store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
        let forceFresh = pendingForceFreshForkByThreadKey.removeValue(forKey: storageKey) ?? false

        Task { @MainActor in
            await store.askSideQuestionScoped(
                hostId: hostId,
                agentId: agentId,
                threadKey: threadKey,
                question: finalQuestion,
                contextSnippet: nil,
                providerOverride: modelOverride?.provider,
                modelOverride: modelOverride?.model,
                attachments: drainedAttachments,
                quotes: drainedQuotes,
                forceFreshFork: forceFresh
            )
        }
    }
}
