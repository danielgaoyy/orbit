import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Scope-Isolated `/btw` Side Question Workbench Pane (*Orbital Quiet Precision*)

struct OrbitMacSideQuestionWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var threadKey: String? = nil
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @Environment(\.colorScheme) private var colorScheme
    @State private var expandedTraceByEntryKey: [String: Bool] = [:]
    @State private var composerFocusNonce: Int = 1
    @State private var isRefreshingSnapshot: Bool = false
    @State private var pendingForceFreshForkByThreadKey: [String: Bool] = [:]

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

    private var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var resolvedThreadKey: String {
        let candidate = (tab?.threadKey ?? threadKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return candidate.isEmpty ? "default" : candidate
    }

    private func resolvedProviderAndModel(
        scope: OrbitInspectorTabScopeContext,
        storageKey: String,
        meta: OrbitSideQuestionThreadMeta?
    ) -> (providerKind: FfiProviderKind?, providerLabel: String, modelLabel: String) {
        let override = store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
        let scopedAgent: FfiAgentCard? = {
            if !scope.agentId.isEmpty, !scope.hostId.isEmpty {
                return store.fleet.hostDetailsById[scope.hostId]?.agents.first(where: { $0.agentId == scope.agentId })
                    ?? store.activeAgent
            }
            return store.activeAgent
        }()

        if let override, !override.isInherit {
            let provSlug = override.provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parsedKind = OrbitStageFailoverLogic.parseProviderKind(from: provSlug)
                ?? scopedAgent?.provider
                ?? store.effectiveComposerProvider
            let provLabel = provSlug.isEmpty
                ? OrbitMacComposerLogic.providerDisplayName(parsedKind)
                : OrbitStageFailoverLogic.displayProviderLabel(for: provSlug)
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
            return scopedAgent?.provider ?? store.effectiveComposerProvider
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
            if let composerModel = store.effectiveComposerModelId?.trimmingCharacters(in: .whitespacesAndNewlines), !composerModel.isEmpty {
                return composerModel
            }
            return OrbitL10n.tr("Default")
        }()
        return (providerKind, providerLabel, modelLabel)
    }

    private func resolveTurnTraceSteps(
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
               let existing = store.stagePool.existingStore(for: sessionScope) {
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
            // Single 36pt Quiet Header (No duplicate internal `/btw #2` tab strip, no resting Refresh icon!)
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

            // Thread-level Write-Blocked Recovery Banner (shown when no per-turn bubble already renders it)
            if let blocked = writeBlockedReason,
               !blocked.isEmpty,
               (latestAssistantBlockedReason?.isEmpty ?? true) {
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

            // Scoped Conversation Transcript (Per-Turn Trace Disclosure Rendered ABOVE Assistant Answer!)
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if messages.isEmpty && !isStreaming {
                            emptySideQuestionPrompts(
                                palette: palette,
                                scope: scope,
                                scopedStageStore: scopedStageStore,
                                hostId: hostId,
                                agentId: agentId,
                                threadKey: tKey,
                                storageKey: key
                            )
                        } else {
                            ForEach(Array(messages.enumerated()), id: \.element.id) { idx, msg in
                                let isLatestAssistant = !msg.isUser && msg.id == latestAssistantId
                                let turnSteps = msg.isUser
                                    ? []
                                    : resolveTurnTraceSteps(
                                        for: msg,
                                        isLatestAssistant: isLatestAssistant,
                                        isThreadStreaming: isStreaming,
                                        threadStorageKey: key
                                    )
                                let precedingUserPrompt: String? = {
                                    guard !msg.isUser, idx > 0 else { return promotePromptText }
                                    return messages[..<idx].last(where: { $0.isUser })?.text ?? promotePromptText
                                }()
                                let turnBlockedReason: String? = {
                                    guard !msg.isUser else { return nil }
                                    if let direct = msg.writeBlockedReason, !direct.isEmpty { return direct }
                                    if let eid = msg.entryId,
                                       let byEntry = store.ui.sideQuestionWriteBlockedByEntryId[eid],
                                       !byEntry.isEmpty {
                                        return byEntry
                                    }
                                    if let byId = store.ui.sideQuestionWriteBlockedByEntryId[msg.id], !byId.isEmpty {
                                        return byId
                                    }
                                    if isLatestAssistant, let threadBlocked = writeBlockedReason, !threadBlocked.isEmpty {
                                        return threadBlocked
                                    }
                                    return nil
                                }()
                                sideQuestionMessageBubble(
                                    msg: msg,
                                    turnSteps: turnSteps,
                                    turnWriteBlockedReason: turnBlockedReason,
                                    promoteInitialPrompt: precedingUserPrompt,
                                    isTurnStreaming: isLatestAssistant && isStreaming,
                                    scope: scope,
                                    hostId: hostId,
                                    agentId: agentId,
                                    threadKey: tKey,
                                    palette: palette
                                )
                                .id(msg.id)
                            }

                            // If streaming just started and no assistant entry exists yet, show Trace above Thinking…
                            if isStreaming && !hasAssistantBubbleForInFlightTurn {
                                VStack(alignment: .leading, spacing: 8) {
                                    if !threadTraceSteps.isEmpty {
                                        sideQuestionTraceCard(
                                            steps: threadTraceSteps,
                                            isStreaming: true,
                                            scope: scope,
                                            palette: palette,
                                            entryTraceKey: "pending::\(key)"
                                        )
                                    }
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.mini)
                                        Text(OrbitL10n.tr("Thinking…"))
                                            .font(.system(size: 13))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.code, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                                .id("inflight-\(key)")
                            }
                        }
                    }
                    .padding(12)
                }
                .onChange(of: messages.last?.id) { _, lastId in
                    if let lastId { scrollProxy.scrollTo(lastId, anchor: .bottom) }
                }
                .onChange(of: messages.last?.text.utf8.count ?? 0) { _, _ in
                    if let lastId = messages.last?.id { scrollProxy.scrollTo(lastId, anchor: .bottom) }
                }
            }

            OrbitMacHairline()

            // Rich Side Question Composer (Clipboard Image Paste + Remote-Staged Attachments)
            OrbitSideQuestionRichComposerView(
                store: store,
                palette: palette,
                hostId: hostId,
                validCwd: scope.validCwd,
                storageKey: key,
                recentSessionFiles: scopedRecentFiles,
                isBusy: isStreaming,
                sendOnEnter: preferences.sendOnEnter,
                fontSize: 13,
                focusNonce: composerFocusNonce,
                onSubmit: { question in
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

    // MARK: - Single 36pt Quiet Header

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
                OrbitProviderIcon(provider: providerKind, size: 12)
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

            if behind > 0 && !isPendingFreshFork {
                Button {
                    refreshSideQuestionContext(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey,
                        storageKey: storageKey
                    )
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 5, height: 5)
                        Text(behind == 1 ? OrbitL10n.tr("1 new · Sync") : OrbitL10n.fmt("%llu new · Sync", behind))
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.warning.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshingSnapshot || isStreaming)
                .help(OrbitL10n.tr("Sync side session with latest main conversation events"))
            } else {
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
                    splitPromoteMenu(
                        palette: palette,
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey,
                        initialPrompt: promotePromptText,
                        prominent: false
                    )
                }

                // `+` Opens a brand-new independent `/btw` tab in the Inspector tab strip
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
                        .font(.system(size: 12, weight: .medium))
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

    // MARK: - 1-Click Split Promote Control + Write-Blocked Recovery Banner (`P1-INSP-02`)

    @ViewBuilder
    private func writeBlockedRecoveryBanner(
        reason: String,
        palette: OrbitPalette,
        hostId: String,
        agentId: String,
        threadKey: String,
        initialPrompt: String?,
        inBubble: Bool = false
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(OrbitL10n.tr("Read-Only Side Session"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
            }
            Spacer(minLength: 6)
            splitPromoteMenu(
                palette: palette,
                hostId: hostId,
                agentId: agentId,
                threadKey: threadKey,
                initialPrompt: initialPrompt ?? reason,
                prominent: true
            )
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
    private func splitPromoteMenu(
        palette: OrbitPalette,
        hostId: String,
        agentId: String,
        threadKey: String,
        initialPrompt: String?,
        prominent: Bool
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
                    Text(OrbitL10n.tr("Promote"))
                        .font(.system(size: 11, weight: prominent ? .semibold : .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(fg)
                .padding(.leading, 7)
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
                    .font(.system(size: 9, weight: .semibold))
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

    // MARK: - Context-Aware Empty Prompts (Scoped to `scope.sessionScope`)

    @ViewBuilder
    private func emptySideQuestionPrompts(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        scopedStageStore: OrbitStageStore?,
        hostId: String,
        agentId: String,
        threadKey: String,
        storageKey: String
    ) -> some View {
        let scopedAgent: FfiAgentCard? = {
            if !agentId.isEmpty, !hostId.isEmpty {
                if let card = store.fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId }) {
                    return card
                }
            }
            if let stageCard = scopedStageStore?.agentCard {
                return stageCard
            }
            if hostId == store.activeScope?.hostId && agentId == store.activeScope?.agentId {
                return store.activeAgent
            }
            return nil
        }()
        let isRunning = (scopedAgent?.isForegroundRunning == true) || (scopedAgent?.isRunning == true)
        let statusLower = (scopedAgent?.statusLabel ?? "").lowercased()
        let hasError = (scopedStageStore?.loadError?.isEmpty == false)
            || statusLower.contains("err")
            || statusLower.contains("fail")
        let gitSnapshot = scope.isHomeOrInvalidCwd ? nil : store.gitReview(hostId: hostId, cwd: scope.validCwd, staged: false)
        let hasDirtyGit = !(gitSnapshot?.changedFiles.isEmpty ?? true)
        let activeFile = scopedStageStore?.insights?.touchedFiles.first?.path
        let suggestions = OrbitSideQuestionSuggestionsLogic.prompts(
            isRunning: isRunning,
            hasError: hasError,
            hasDirtyGit: hasDirtyGit,
            activeFile: activeFile
        )

        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Ask a read-only side question without interrupting the active turn."))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgMuted)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(suggestions, id: \.self) { prompt in
                    Button {
                        submitSideQuestion(
                            question: prompt,
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            storageKey: storageKey
                        )
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkle")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                            Text(prompt)
                                .font(.system(size: 13))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 8)
    }

    // MARK: - Message Bubble (Trace Disclosure Rendered ABOVE Assistant Answer!)

    @ViewBuilder
    private func sideQuestionMessageBubble(
        msg: OrbitSideQuestionMessage,
        turnSteps: [OrbitSideQuestionTraceStep],
        turnWriteBlockedReason: String?,
        promoteInitialPrompt: String?,
        isTurnStreaming: Bool,
        scope: OrbitInspectorTabScopeContext,
        hostId: String,
        agentId: String,
        threadKey: String,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(msg.isUser ? OrbitL10n.tr("You") : "/btw")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(msg.isUser ? palette.fgSecondary : palette.fgMuted)
                Spacer()
                if !msg.isUser && !msg.text.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(msg.text, forType: .string)
                        store.showToast(OrbitL10n.tr("Copied answer"), style: .info)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Copy"))

                    Button {
                        let sendNow = NSEvent.modifierFlags.contains(.shift)
                        if sendNow {
                            Task { @MainActor in
                                await store.sendImmediateMainPrompt(msg.text)
                            }
                        } else {
                            store.sendPromptTextToComposer(msg.text, autoSubmit: false)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 11))
                            Text(OrbitL10n.tr("Send to Main"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Send to main (⇧-Click to send now)"))
                }
            }

            if msg.isUser {
                Text(msg.text)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
            } else {
                // Per-turn Thinking & Tool Trace disclosure rendered ABOVE the assistant answer!
                if !turnSteps.isEmpty {
                    sideQuestionTraceCard(
                        steps: turnSteps,
                        isStreaming: isTurnStreaming,
                        scope: scope,
                        palette: palette,
                        entryTraceKey: msg.entryId ?? msg.id
                    )
                }

                if let blocked = turnWriteBlockedReason, !blocked.isEmpty {
                    writeBlockedRecoveryBanner(
                        reason: blocked,
                        palette: palette,
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey,
                        initialPrompt: promoteInitialPrompt ?? blocked,
                        inBubble: true
                    )
                }

                if msg.text.isEmpty {
                    if turnWriteBlockedReason == nil {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(OrbitL10n.tr("Thinking…"))
                                .font(.system(size: 13))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                } else {
                    OrbitInspectorAsyncMarkdownView(
                        markdown: msg.text,
                        density: preferences.density,
                        compact: true,
                        store: store,
                        cacheKey: "btw::\(msg.id)::\(msg.text.utf8.count)",
                        scope: scope
                    )
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            msg.isUser ? palette.elevated : palette.code,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func sideQuestionTraceCard(
        steps: [OrbitSideQuestionTraceStep],
        isStreaming: Bool,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette,
        entryTraceKey: String
    ) -> some View {
        let isExpanded = expandedTraceByEntryKey[entryTraceKey] ?? isStreaming
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expandedTraceByEntryKey[entryTraceKey] = !isExpanded
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    OrbitLucideIcon(.brain, size: 12)
                        .foregroundStyle(palette.fgSecondary)
                    Text(OrbitL10n.fmt("Trace (%d)", steps.count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer()
                    if isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.65)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(steps) { step in
                        let locations = step.detail.map { OrbitSideQuestionTracePathLogic.extractLocations(from: $0) } ?? []
                        HStack(alignment: .top, spacing: 6) {
                            stepIcon(for: step, palette: palette)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(step.label)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(step.isError ? palette.danger : palette.fgPrimary)
                                if let detail = step.detail, !detail.isEmpty {
                                    let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if locations.count == 1,
                                       locations[0].displayText == trimmedDetail || locations[0].path == trimmedDetail {
                                        let loc = locations[0]
                                        Button {
                                            scope.openFileAtLocation(path: loc.path, line: loc.line, store: store)
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: "doc.text")
                                                    .font(.system(size: 11))
                                                Text(loc.displayText)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .underline()
                                                    .lineLimit(1)
                                            }
                                            .foregroundStyle(palette.fgSecondary)
                                        }
                                        .buttonStyle(.plain)
                                    } else {
                                        Text(detail)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(4)
                                        if !locations.isEmpty {
                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 5) {
                                                    ForEach(locations, id: \.self) { loc in
                                                        Button {
                                                            scope.openFileAtLocation(path: loc.path, line: loc.line, store: store)
                                                        } label: {
                                                            HStack(spacing: 3) {
                                                                Image(systemName: "arrow.up.right.doc")
                                                                    .font(.system(size: 11))
                                                                Text(loc.displayText)
                                                                    .font(.system(size: 11, design: .monospaced))
                                                                    .lineLimit(1)
                                                            }
                                                            .foregroundStyle(palette.fgSecondary)
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(palette.subtleFill, in: Capsule())
                                                        }
                                                        .buttonStyle(.plain)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(8)
        .background(palette.elevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func stepIcon(for step: OrbitSideQuestionTraceStep, palette: OrbitPalette) -> some View {
        if step.isRunning {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
                .frame(width: 12, height: 12)
        } else if step.isError {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.danger)
        } else if step.kind.lowercased().contains("think") || step.kind.lowercased().contains("reason") {
            Image(systemName: "sparkles")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
        } else {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func refreshSideQuestionContext(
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

    private func submitSideQuestion(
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
           !legacy.isEmpty {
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

// MARK: - Rich Side Question Composer (Clipboard Image Paste + Remote-Staged Attachments)

private struct OrbitSideQuestionRichComposerView: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let hostId: String
    let validCwd: String?
    let storageKey: String
    let recentSessionFiles: [FfiSessionTouchedFile]
    let isBusy: Bool
    let sendOnEnter: Bool
    let fontSize: CGFloat
    let focusNonce: Int
    let onSubmit: (String) -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draftText: String = ""
    @State private var hasMarkedText: Bool = false
    @State private var measuredHeight: CGFloat = 28
    @State private var isDropTargeted: Bool = false
    @State private var isWorkspacePickerOpen: Bool = false
    @State private var workspaceSearchQuery: String = ""
    @State private var promptHistory: [String] = []
    @State private var historyCursor: Int? = nil
    @State private var savedDraftBeforeHistory: String? = nil

    private let minHeight: CGFloat = 28
    private let maxHeight: CGFloat = 132

    private var combinedQuotes: [String] {
        var out: [String] = []
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            out.append(legacy)
        }
        for q in store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] ?? [] {
            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !out.contains(clean) {
                out.append(clean)
            }
        }
        return out
    }

    private var pendingAttachments: [OrbitSideQuestionAttachmentDraft] {
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
    }

    private var activeOverride: OrbitSideQuestionModelOverride? {
        store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
    }

    private var availableCatalogs: [FfiProviderModelCatalog] {
        if let hostCatalogs = store.fleet.hostDetailsById[hostId]?.providerCatalogs, !hostCatalogs.isEmpty {
            return hostCatalogs
        }
        if let activeHostCatalogs = store.fleet.activeHostDetail?.providerCatalogs, !activeHostCatalogs.isEmpty {
            return activeHostCatalogs
        }
        if !store.activeProviderCatalogs.isEmpty {
            return store.activeProviderCatalogs
        }
        let standard: [FfiProviderKind] = [.claudeCode, .codex, .geminiCli, .antigravity]
        return standard.map { fallbackProviderCatalog(provider: $0) }
    }

    private var overridePillLabel: String {
        guard let override = activeOverride, !override.isInherit else {
            return OrbitL10n.tr("Inherit session")
        }
        let prov = override.provider.map { OrbitStageFailoverLogic.displayProviderLabel(for: $0) } ?? ""
        if let model = override.model, !model.isEmpty {
            return prov.isEmpty ? model : "\(prov) · \(model)"
        }
        return prov.isEmpty ? OrbitL10n.tr("Inherit session") : prov
    }

    var body: some View {
        let quotes = combinedQuotes
        let attachments = pendingAttachments
        let canSend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        let showStop = isBusy && draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        let clampedHeight = clampHeight(draftText.isEmpty && !hasMarkedText ? minHeight : measuredHeight)
        let sendHint = sendOnEnter
            ? "↵ \(OrbitL10n.tr("Send")) · ⇧↵ \(OrbitL10n.tr("Newline"))"
            : "⌘↵ \(OrbitL10n.tr("Send"))"

        VStack(alignment: .leading, spacing: 6) {
            if !quotes.isEmpty || !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(quotes.enumerated()), id: \.offset) { _, snippet in
                            HStack(spacing: 4) {
                                Image(systemName: "text.quote")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                Text(snippet.replacingOccurrences(of: "\n", with: " "))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 160, alignment: .leading)
                                Button {
                                    removeQuote(snippet)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                        }

                        ForEach(attachments) { item in
                            let isImg = (item.mimeType ?? "").lowercased().hasPrefix("image/")
                            HStack(spacing: 4) {
                                Image(systemName: item.isWorkspaceFile ? "doc.text" : (isImg ? "photo" : "paperclip"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                Text(item.displayName)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 140, alignment: .leading)
                                Button {
                                    removeAttachment(id: item.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                        }
                    }
                    .padding(.horizontal, 9)
                }
                .padding(.top, 7)
            }

            ZStack(alignment: .topLeading) {
                if draftText.isEmpty && !hasMarkedText {
                    Text(OrbitL10n.tr("Ask /btw without interrupting the active turn…"))
                        .font(.system(size: fontSize, weight: .regular))
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .padding(.leading, OrbitMacComposerLogic.editorCaretClearancePadding)
                        .padding(.top, 4)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }

                OrbitSideQuestionComposerTextViewBridge(
                    text: $draftText,
                    hasMarkedText: $hasMarkedText,
                    measuredHeight: $measuredHeight,
                    fontSize: fontSize,
                    minHeight: minHeight,
                    maxHeight: maxHeight,
                    sendOnEnter: sendOnEnter,
                    focusNonce: focusNonce,
                    onTextEdited: {
                        historyCursor = nil
                        savedDraftBeforeHistory = nil
                    },
                    onSubmit: submitNow,
                    onEscapeKey: returnFocusToMainStageComposer,
                    onHistoryNavigate: handleHistoryNavigate,
                    onDropFiles: attachLocalURLs,
                    onPastePngImage: { pngData, filename in
                        attachInlineImageBytes(pngData: pngData, filename: filename)
                    },
                    onPasteTiffImage: { tiffData, filename in
                        if let rep = NSBitmapImageRep(data: tiffData),
                           let pngData = rep.representation(using: .png, properties: [:]) {
                            attachInlineImageBytes(pngData: pngData, filename: filename)
                        }
                    },
                    onDragTargetedChanged: { targeted in
                        if isDropTargeted != targeted {
                            isDropTargeted = targeted
                        }
                    }
                )
                .frame(height: clampedHeight)
            }
            .padding(.horizontal, 8)
            .padding(.top, (quotes.isEmpty && attachments.isEmpty) ? 6 : 0)

            HStack(spacing: 6) {
                Menu {
                    Button {
                        presentLocalAttachmentPicker()
                    } label: {
                        Label(OrbitL10n.tr("Attach Local File or Image…"), systemImage: "paperclip")
                    }

                    Button {
                        pasteClipboardImage()
                    } label: {
                        Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                    }

                    if let validCwd, !validCwd.isEmpty {
                        Button {
                            store.requestWorkspaceFiles(hostId: hostId, cwd: validCwd)
                            workspaceSearchQuery = ""
                            isWorkspacePickerOpen = true
                        } label: {
                            Label(OrbitL10n.tr("Attach Workspace File…"), systemImage: "folder.badge.plus")
                        }
                    }

                    if !recentSessionFiles.isEmpty {
                        Divider()
                        Section(OrbitL10n.tr("Recent Session Files")) {
                            ForEach(recentSessionFiles, id: \.path) { touched in
                                Button {
                                    attachWorkspaceFile(path: touched.path)
                                } label: {
                                    Label(OrbitPathLogic.basename(touched.path), systemImage: "doc.text")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 24, height: 24)
                        .background(palette.subtleFill, in: Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Attach file, image, or workspace context"))
                .popover(isPresented: $isWorkspacePickerOpen, arrowEdge: .top) {
                    workspaceFilePickerPopover
                }

                Menu {
                    Button {
                        store.workbench.sideQuestionModelOverrideByThreadKey.removeValue(forKey: storageKey)
                    } label: {
                        HStack {
                            Text(OrbitL10n.tr("Inherit session"))
                            if activeOverride == nil || activeOverride?.isInherit == true {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(availableCatalogs, id: \.provider) { catalog in
                        let provSlug = OrbitStageFailoverLogic.wireProviderSlug(for: catalog.provider)
                        let provTitle = OrbitMacComposerLogic.providerDisplayName(catalog.provider)
                        Menu(provTitle) {
                            Button {
                                store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                    OrbitSideQuestionModelOverride(provider: provSlug, model: nil)
                            } label: {
                                Text(OrbitL10n.tr("Provider Default"))
                            }
                            if !catalog.models.isEmpty {
                                Divider()
                                ForEach(catalog.models, id: \.id) { spec in
                                    Button {
                                        store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                            OrbitSideQuestionModelOverride(provider: provSlug, model: spec.id)
                                    } label: {
                                        Text(spec.label.isEmpty ? spec.id : spec.label)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                            .font(.system(size: 11, weight: .medium))
                        Text(overridePillLabel)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(
                        (activeOverride == nil || activeOverride?.isInherit == true)
                            ? palette.fgMuted
                            : palette.fgPrimary
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(palette.subtleFill.opacity(0.75), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(maxWidth: 185, alignment: .leading)
                .help(OrbitL10n.tr("Override provider or model for this /btw thread"))

                Spacer(minLength: 4)

                Group {
                    if showStop {
                        Button(action: onStop) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11, weight: .bold))
                                .frame(width: 13, height: 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .tint(palette.danger)
                        .help(OrbitL10n.tr("Stop /btw"))
                    } else {
                        Button(action: submitNow) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 13, height: 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .disabled(!canSend)
                        .help("\(OrbitL10n.tr("Send")) (\(sendHint))")
                    }
                }
                .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 7)
        }
        .orbitLiquidGlassSurface(cornerRadius: 14)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.borderStrong, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .png, .tiff, .image], isTargeted: $isDropTargeted) { providers in
            handleDropProviders(providers)
        }
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: showStop)
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
    }

    @ViewBuilder
    private var workspaceFilePickerPopover: some View {
        let allFiles = store.workspaceFiles(hostId: hostId, cwd: validCwd)
        let phase = store.workspaceFilesPhase(hostId: hostId, cwd: validCwd)
        let query = workspaceSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [String] = {
            if query.isEmpty {
                return Array(allFiles.prefix(40))
            }
            return Array(allFiles.filter { $0.lowercased().contains(query) }.prefix(40))
        }()

        VStack(alignment: .leading, spacing: 8) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter workspace files…"),
                text: $workspaceSearchQuery,
                palette: palette
            )

            if filtered.isEmpty {
                Text(
                    phase == .loading
                        ? OrbitL10n.tr("Loading workspace files…")
                        : OrbitL10n.tr("No matching workspace files")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered, id: \.self) { path in
                            Button {
                                attachWorkspaceFile(path: path)
                                isWorkspacePickerOpen = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(OrbitPathLogic.basename(path))
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(path)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func clampHeight(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite, raw > 0 else { return minHeight }
        return min(maxHeight, max(minHeight, ceil(raw)))
    }

    private func submitNow() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty else { return }
        if !trimmed.isEmpty && promptHistory.last != trimmed {
            promptHistory.append(trimmed)
            if promptHistory.count > 32 {
                promptHistory.removeFirst(promptHistory.count - 32)
            }
        }
        historyCursor = nil
        savedDraftBeforeHistory = nil
        draftText = ""
        measuredHeight = minHeight
        onSubmit(trimmed)
    }

    private func returnFocusToMainStageComposer() -> Bool {
        guard !isBusy, draftText.isEmpty, pendingAttachments.isEmpty else {
            return false
        }
        if let controller = (NSApp.keyWindow?.windowController as? MainWorkspaceWindowController)
            ?? (NSApp.mainWindow?.windowController as? MainWorkspaceWindowController) {
            controller.focusComposer()
            return true
        }
        return false
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
        guard delta != 0, !promptHistory.isEmpty else { return false }
        if delta < 0 {
            guard draftText.isEmpty || historyCursor != nil else { return false }
            if let current = historyCursor {
                guard current > 0 else { return false }
                let next = max(0, current + delta)
                historyCursor = next
                draftText = promptHistory[next]
                return true
            } else {
                savedDraftBeforeHistory = draftText
                let next = max(0, promptHistory.count + delta)
                historyCursor = next
                draftText = promptHistory[next]
                return true
            }
        } else {
            guard let current = historyCursor else { return false }
            let next = current + delta
            if next >= promptHistory.count {
                historyCursor = nil
                draftText = savedDraftBeforeHistory ?? ""
                savedDraftBeforeHistory = nil
                return true
            }
            historyCursor = next
            draftText = promptHistory[next]
            return true
        }
    }

    private func removeQuote(_ snippet: String) {
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           legacy == snippet {
            store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
        }
        if var list = store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] {
            list.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines) == snippet }
            if list.isEmpty {
                store.workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey)
            } else {
                store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] = list
            }
        }
    }

    private func removeAttachment(id: String) {
        guard var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey)
        } else {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
        }
    }

    private func attachInlineImageBytes(pngData: Data, filename: String) {
        guard !pngData.isEmpty else { return }
        guard pngData.count <= OrbitMacComposerParityLogic.maxAttachmentUploadBytes else {
            store.showToast(OrbitL10n.tr("Attachment exceeds 50 MB upload limit"), style: .warning)
            return
        }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        let cleanName = filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "clipboard-\(Int(Date().timeIntervalSince1970)).png"
            : filename
        list.append(
            OrbitSideQuestionAttachmentDraft(
                displayName: cleanName,
                path: nil,
                mimeType: "image/png",
                isWorkspaceFile: false,
                inlineBytes: pngData
            )
        )
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func pasteClipboardImage() {
        if let png = OrbitClipboardAndDropExtractor.extractClipboardPngData(), !png.isEmpty {
            attachInlineImageBytes(pngData: png, filename: "clipboard-\(Int(Date().timeIntervalSince1970)).png")
            return
        }
        store.showToast(OrbitL10n.tr("No image found on clipboard"), style: .info)
    }

    private func attachWorkspaceFile(path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        guard !list.contains(where: { $0.path == trimmed && $0.isWorkspaceFile }) else { return }
        let ext = (trimmed as NSString).pathExtension
        let mime = ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
        list.append(
            OrbitSideQuestionAttachmentDraft(
                displayName: OrbitPathLogic.basename(trimmed),
                path: trimmed,
                mimeType: mime,
                isWorkspaceFile: true
            )
        )
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func attachLocalURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        for url in urls where url.isFileURL {
            let path = url.path
            guard !path.isEmpty, !list.contains(where: { $0.path == path && !$0.isWorkspaceFile }) else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            list.append(
                OrbitSideQuestionAttachmentDraft(
                    displayName: url.lastPathComponent,
                    path: path,
                    mimeType: mime,
                    isWorkspaceFile: false
                )
            )
        }
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func presentLocalAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = OrbitL10n.tr("Attach")
        let handleSelection: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            attachLocalURLs(panel.urls)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                Task { @MainActor in handleSelection(response) }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in handleSelection(response) }
            }
        }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        OrbitClipboardAndDropExtractor.extractDroppedItems(
            from: providers,
            allowInlineImages: true,
            onFileURLs: { urls in
                attachLocalURLs(urls)
            },
            onPngImage: { pngBytes, filename in
                attachInlineImageBytes(pngData: pngBytes, filename: filename)
            }
        )
    }
}

private struct OrbitSideQuestionComposerTextViewBridge: NSViewRepresentable {
    @Binding var text: String
    @Binding var hasMarkedText: Bool
    @Binding var measuredHeight: CGFloat
    let fontSize: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let sendOnEnter: Bool
    let focusNonce: Int
    let onTextEdited: () -> Void
    let onSubmit: () -> Void
    let onEscapeKey: () -> Bool
    let onHistoryNavigate: (Int) -> Bool
    let onDropFiles: ([URL]) -> Void
    let onPastePngImage: (Data, String) -> Void
    let onPasteTiffImage: (Data, String) -> Void
    let onDragTargetedChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = OrbitMacComposerScrollView()

        let textView = OrbitMacComposerTextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        _ = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)
        textView.sendOnEnter = sendOnEnter
        _ = textView.applyFontIfNeeded(fontSize)

        textView.onSubmitRequested = { [weak coordinator] in
            coordinator?.parent.onSubmit()
        }
        textView.onEscapeKey = { [weak coordinator] in
            coordinator?.parent.onEscapeKey() ?? false
        }
        textView.onHistoryNavigate = { [weak coordinator] delta in
            coordinator?.parent.onHistoryNavigate(delta) ?? false
        }
        textView.onFilesDropped = { [weak coordinator] urls in
            coordinator?.parent.onDropFiles(urls)
        }
        textView.onImagePasted = { [weak coordinator] data, filename in
            coordinator?.parent.onPastePngImage(data, filename)
        }
        textView.onTiffImagePasted = { [weak coordinator] tiffData, filename in
            coordinator?.parent.onPasteTiffImage(tiffData, filename)
        }
        textView.onDragTargetedChanged = { [weak coordinator] targeted in
            coordinator?.parent.onDragTargetedChanged(targeted)
        }
        textView.onMarkedTextStateChanged = { [weak coordinator] marked in
            coordinator?.handleMarkedTextChanged(marked)
        }
        textView.onMeasuredHeightChanged = { [weak coordinator] nextHeight in
            guard let coordinator else { return }
            if abs(coordinator.parent.measuredHeight - nextHeight) > 0.5 {
                coordinator.parent.measuredHeight = nextHeight
            }
        }

        coordinator.lastSyncedText = textView.string
        scrollView.documentView = textView
        coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitMacComposerTextView else { return }

        textView.sendOnEnter = sendOnEnter
        let boundsChanged = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)
        let fontChanged = textView.applyFontIfNeeded(fontSize)

        let storageLength = textView.textStorage?.length ?? 0
        let matchesLastSynced = (text == coordinator.lastSyncedText && storageLength == text.utf16.count)
        let needsTextReplace = !matchesLastSynced && !textView.hasMarkedText() && (textView.string != text)

        if needsTextReplace {
            textView.resetForProgrammaticReplacement()
            let newLength = (text as NSString).length
            coordinator.isApplyingUpdate = true
            textView.string = text
            coordinator.lastSyncedText = text
            textView.setSelectedRange(NSRange(location: newLength, length: 0))
            coordinator.isApplyingUpdate = false
            let measurement = textView.reportMeasuredHeightIfNeeded(
                forAvailableWidth: scrollView.contentSize.width,
                allowMaxHeightFastPath: false
            )
            if let composerScroll = scrollView as? OrbitMacComposerScrollView {
                composerScroll.syncAfterTextChange(
                    targetHeight: measurement.clampedHeight,
                    rawContentHeight: measurement.rawHeight,
                    isEmpty: text.isEmpty
                )
            } else if text.isEmpty {
                scrollView.contentView.setBoundsOrigin(.zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else {
                textView.scrollRangeToVisible(textView.selectedRange())
            }
        } else if fontChanged || boundsChanged {
            textView.reportMeasuredHeightIfNeeded(
                forAvailableWidth: scrollView.contentSize.width,
                allowMaxHeightFastPath: false
            )
        }

        if coordinator.lastFocusNonce != focusNonce {
            coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitSideQuestionComposerTextViewBridge
        weak var textView: OrbitMacComposerTextView?
        var lastFocusNonce: Int = 0
        var lastSyncedText: String = ""
        var wasMarkedTextActive: Bool = false
        var isApplyingUpdate: Bool = false

        init(parent: OrbitSideQuestionComposerTextViewBridge) {
            self.parent = parent
        }

        func handleMarkedTextChanged(_ marked: Bool) {
            guard marked != wasMarkedTextActive else { return }
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            if !marked, let tv = textView {
                let current = tv.string
                lastSyncedText = current
                if parent.text != current {
                    parent.text = current
                    parent.onTextEdited()
                }
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView else { return }
            let marked = tv.hasMarkedText()
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            guard !marked else { return }
            let currentText = tv.string
            lastSyncedText = currentText
            if parent.text != currentText {
                parent.text = currentText
                parent.onTextEdited()
            }
        }
    }
}
