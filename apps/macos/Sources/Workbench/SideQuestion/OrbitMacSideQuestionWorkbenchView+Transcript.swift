import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import SwiftUI

// MARK: - Unified `/btw` Side Question Conversation Surface (100% Main Stage Component Parity)

extension OrbitMacSideQuestionWorkbenchView {
    @ViewBuilder
    func sideQuestionConversationSurface(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        scopedStageStore: OrbitStageStore?,
        hostId: String,
        agentId: String,
        threadKey: String,
        storageKey: String,
        turns: [OrbitProjectedSideQuestionTurn],
        scopedRecentFiles: [FfiSessionTouchedFile],
        isStreaming: Bool,
        behindEvents: UInt64,
        hasMessages: Bool,
        promotePromptText: String?
    ) -> some View {
        let orderedTurnKeys = turns.map(\.id)
        let contentRevision = OrbitSideQuestionTurnProjection.contentRevision(
            turns: turns,
            isStreaming: isStreaming
        )
        let effectiveCwd = scope.validCwd ?? scope.effectiveCwd

        OrbitMacStreamConversationSurface(
            preferences: preferences,
            controller: conversationController,
            scopeKey: "btw::\(storageKey)",
            orderedTurnKeys: orderedTurnKeys,
            contentRevision: contentRevision,
            isRunning: isStreaming,
            hasTurns: !turns.isEmpty,
            centersEmptyOverlay: false,
            anchorRegistry: turnAnchorRegistry
        ) {
            ForEach(Array(turns.enumerated()), id: \.element.id) { idx, turn in
                let isLastTurn = idx == turns.count - 1
                let topGap: CGFloat = idx == 0 ? 0 : 20

                OrbitSideQuestionTurnRowView(
                    turn: turn,
                    isLastTurn: isLastTurn,
                    scope: scope,
                    cwd: effectiveCwd,
                    hostId: hostId,
                    agentId: agentId,
                    threadKey: threadKey,
                    store: store,
                    preferences: preferences,
                    router: stageActionRouter,
                    palette: palette,
                    onSendToMain: { text in
                        sendAnswerToScopedMainSession(text, scope: scope)
                    },
                    writeBlockedBanner: { reason, initialPrompt in
                        writeBlockedRecoveryBanner(
                            reason: reason,
                            palette: palette,
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            initialPrompt: initialPrompt,
                            inBubble: true
                        )
                    }
                )
                .background(
                    OrbitMacTurnFrameReporter(
                        turnKey: turn.id,
                        anchorRegistry: turnAnchorRegistry
                    )
                )
                .padding(.top, topGap)
            }
        } emptyOverlay: {
            emptySideQuestionPrompts(
                palette: palette,
                scope: scope,
                scopedStageStore: scopedStageStore,
                hostId: hostId,
                agentId: agentId,
                threadKey: threadKey,
                storageKey: storageKey
            )
        } bottomDock: {
            OrbitSideQuestionRichComposerView(
                store: store,
                preferences: preferences,
                palette: palette,
                hostId: hostId,
                scopeMatchesActiveHost: scope.matchesActiveStoreHost(store),
                validCwd: scope.validCwd,
                storageKey: storageKey,
                recentSessionFiles: scopedRecentFiles,
                isBusy: isStreaming,
                focusNonce: composerFocusNonce,
                behindEvents: behindEvents,
                hasMessages: hasMessages,
                isRefreshingSnapshot: isRefreshingSnapshot,
                onSubmit: { question in
                    conversationController.requestScrollToBottom()
                    submitSideQuestion(
                        question: question,
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey,
                        storageKey: storageKey
                    )
                },
                onStop: {
                    store.cancelSideQuestionScoped(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey
                    )
                },
                onSyncContext: {
                    refreshSideQuestionContext(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: threadKey,
                        storageKey: storageKey
                    )
                },
                onPromote: { newWorktree in
                    Task { @MainActor in
                        await store.promoteSideQuestionToSession(
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            newWorktree: newWorktree,
                            initialPrompt: promotePromptText
                        )
                    }
                },
                onNewThread: {
                    openFreshSideQuestionTab(scope: scope)
                },
                onResetThread: {
                    Task { @MainActor in
                        pendingForceFreshForkByThreadKey.removeValue(forKey: storageKey)
                        await store.resetSideQuestionThread(
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey
                        )
                    }
                }
            )
            .id(storageKey)
        }
    }

    // MARK: - Context-Aware Empty Prompts (Minimalist Borderless Hover Rows on `palette.canvas`)

    @ViewBuilder
    func emptySideQuestionPrompts(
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

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Text("/btw")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                }
                Text(OrbitL10n.tr("Ask a read-only side question without interrupting the active turn."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(suggestions, id: \.self) { prompt in
                    OrbitSideQuestionEmptyPromptRow(
                        prompt: prompt,
                        palette: palette
                    ) {
                        conversationController.requestScrollToBottom()
                        submitSideQuestion(
                            question: prompt,
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: threadKey,
                            storageKey: storageKey
                        )
                    }
                }
            }
        }
        .padding(.top, 8)
    }

    private func sendAnswerToScopedMainSession(_ text: String, scope: OrbitInspectorTabScopeContext) {
        let sendNow = NSEvent.modifierFlags.contains(.shift)
        if sendNow {
            if let targetScope = scope.sessionScope {
                Task { @MainActor in
                    if targetScope == store.activeScope {
                        await store.sendImmediateMainPrompt(text)
                    } else {
                        await store.sendDirectMessage(to: targetScope, prompt: text)
                        store.showToast(OrbitL10n.tr("Sent to session conversation"), style: .success)
                    }
                }
            } else if scope.matchesActiveStoreHost(store) {
                Task { @MainActor in
                    await store.sendImmediateMainPrompt(text)
                }
            } else {
                store.showToast(OrbitL10n.tr("Select a session on this host first"), style: .warning)
            }
        } else {
            if let targetScope = scope.sessionScope {
                if targetScope != store.activeScope {
                    store.selectSession(hostId: targetScope.hostId, agentId: targetScope.agentId)
                }
                store.sendPromptTextToComposer(text, autoSubmit: false)
            } else if scope.matchesActiveStoreHost(store) {
                store.sendPromptTextToComposer(text, autoSubmit: false)
            } else {
                store.showToast(OrbitL10n.tr("Select a session on this host first"), style: .warning)
            }
        }
    }
}

// MARK: - Main-Stage-Aligned `/btw` Turn Row (Liquid Glass Prompt Bubble + Step Group Disclosure + Borderless Prose)

private struct OrbitSideQuestionTurnRowView<WriteBlockedBanner: View>: View {
    let turn: OrbitProjectedSideQuestionTurn
    let isLastTurn: Bool
    let scope: OrbitInspectorTabScopeContext
    let cwd: String
    let hostId: String
    let agentId: String
    let threadKey: String
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let router: OrbitMacStageActionRouter
    let palette: OrbitPalette
    let onSendToMain: (String) -> Void
    @ViewBuilder let writeBlockedBanner: (String, String) -> WriteBlockedBanner

    @State private var hoverState = OrbitTurnHoverState()

    var body: some View {
        let projectedSteps: OrbitProjectedStepGroup? = turn.traceSteps.isEmpty
            ? nil
            : OrbitSideQuestionTurnProjection.projectStepGroup(
                steps: turn.traceSteps,
                turnIndex: turn.turnIndex,
                isStreaming: turn.isStreaming
            )
        let hasAssistantText = !turn.assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showsThinkingRow = turn.isStreaming
            && !hasAssistantText
            && projectedSteps == nil
            && (turn.writeBlockedReason?.isEmpty ?? true)
        let showsFooter = hasAssistantText && !turn.isStreaming

        VStack(alignment: .leading, spacing: 14) {
            if let promptItem = turn.userPromptItem {
                let pres = OrbitMacStageLogic.extractPromptPresentation(from: promptItem)
                if !pres.isEmpty {
                    OrbitMacUserPromptBubble(
                        item: promptItem,
                        presentation: pres,
                        cwd: cwd,
                        density: preferences.density,
                        highlightQuery: "",
                        allowRewind: false,
                        router: router
                    )
                    .equatable()
                }
            }

            if let stepGroup = projectedSteps {
                OrbitMacStepGroupDisclosure(
                    items: stepGroup.items,
                    summary: stepGroup.summary,
                    isWorkActive: turn.isStreaming && !hasAssistantText,
                    isTrailingLatest: isLastTurn && !hasAssistantText,
                    autoOpenForError: stepGroup.hasError,
                    liveStartedAtMs: nil,
                    foldHint: nil,
                    cwd: cwd,
                    density: preferences.density,
                    highlightQuery: "",
                    router: router,
                    agentId: agentId,
                    turnIndex: turn.turnIndex,
                    workOrdinal: 0,
                    anchorSeq: Int64(turn.turnIndex + 1),
                    stepDisplayMode: preferences.stepDisplayMode
                )
                .equatable()
            }

            if let blocked = turn.writeBlockedReason, !blocked.isEmpty {
                writeBlockedBanner(blocked, turn.promoteInitialPrompt ?? blocked)
            }

            if hasAssistantText {
                OrbitInspectorAsyncMarkdownView(
                    markdown: turn.assistantText,
                    density: preferences.density,
                    compact: false,
                    store: store,
                    cacheKey: "btw::\(turn.assistantMessage?.id ?? turn.id)::\(turn.assistantText.utf8.count)",
                    scope: scope,
                    streaming: turn.isStreaming,
                    externalRouter: router
                )
            } else if showsThinkingRow {
                HStack(spacing: 7) {
                    OrbitMacActivitySpinner(.inline)
                    Text(OrbitL10n.tr("Thinking…"))
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 3)
            }

            if showsFooter {
                sideQuestionTurnFooter(replyText: turn.assistantText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if hoverState.isHovered != hovering {
                hoverState.isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private func sideQuestionTurnFooter(replyText: String) -> some View {
        let isVisible = isLastTurn || hoverState.isHovered
        ZStack(alignment: .leading) {
            Color.clear
                .frame(height: OrbitStageFooterStyle.buttonSize)
            if isVisible {
                HStack(spacing: 6) {
                    OrbitMacStageCopyButton(text: replyText)

                    OrbitMacGhostActionButton(
                        cornerRadius: OrbitStageFooterStyle.buttonCornerRadius,
                        horizontalPadding: 6,
                        minSize: CGSize(width: 22, height: OrbitStageFooterStyle.buttonSize)
                    ) {
                        onSendToMain(replyText)
                    } label: { isHovered in
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 11, weight: .medium))
                            Text(OrbitL10n.tr("Send to Main"))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(
                            isHovered
                                ? OrbitStageFooterStyle.hoveredActionForeground(in: palette)
                                : OrbitStageFooterStyle.restingForeground(in: palette)
                        )
                    }
                    .help(OrbitL10n.tr("Send to main (⇧-Click to send now)"))
                }
                .transition(.opacity)
            }
        }
        .frame(height: OrbitStageFooterStyle.buttonSize)
        .animation(.easeOut(duration: 0.14), value: isVisible)
    }
}

// MARK: - Quiet Hover Prompt Row for Empty `/btw` Thread

private struct OrbitSideQuestionEmptyPromptRow: View {
    let prompt: String
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isHovered ? palette.fgSecondary : palette.fgMuted)
                    .frame(width: 16, alignment: .center)
                Text(prompt)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                isHovered ? palette.activeRowFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }
}
