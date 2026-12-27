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
        hostId: String,
        agentId: String,
        threadKey: String,
        storageKey: String,
        turns: [OrbitProjectedSideQuestionTurn],
        scopedRecentFiles: [FfiSessionTouchedFile],
        isStreaming: Bool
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
            let mountedRange = OrbitMacStreamTurnWindowing.mountedIndexRange(
                orderedTurnKeys: orderedTurnKeys,
                visibleWindow: conversationController.visibleTurnWindow,
                isNearBottom: conversationController.isNearBottom,
                scrollToTurnKey: conversationController.scrollToTurnKey
            )
            ForEach(Array(turns.enumerated()), id: \.element.id) { idx, turn in
                let isLastTurn = idx == turns.count - 1
                let topGap: CGFloat = idx == 0 ? 0 : 20

                if let collapsed = OrbitMacStreamTurnWindowing.collapsedHeight(
                    forIndex: idx,
                    turnKey: turn.id,
                    isLastTurn: isLastTurn,
                    mountedRange: mountedRange,
                    anchorRegistry: turnAnchorRegistry
                ) {
                    OrbitMacStreamOffscreenTurnPlaceholder(
                        turnKey: turn.id,
                        height: collapsed,
                        topGap: topGap,
                        anchorRegistry: turnAnchorRegistry
                    )
                    .equatable()
                } else {
                    OrbitSideQuestionTurnRowView(
                        turn: turn,
                        isLastTurn: isLastTurn,
                        scope: scope,
                        cwd: effectiveCwd,
                        agentId: agentId,
                        store: store,
                        density: preferences.density,
                        stepDisplayMode: preferences.stepDisplayMode,
                        router: stageActionRouter,
                        palette: palette
                    )
                    .equatable()
                    .background(
                        OrbitMacTurnFrameReporter(
                            turnKey: turn.id,
                            anchorRegistry: turnAnchorRegistry
                        )
                    )
                    .padding(.top, topGap)
                }
            }
        } emptyOverlay: {
            EmptyView()
        } bottomDock: {
            OrbitSideQuestionRichComposerView(
                store: store,
                preferences: preferences,
                palette: palette,
                hostId: hostId,
                sessionScope: scope.sessionScope,
                validCwd: scope.validCwd,
                storageKey: storageKey,
                recentSessionFiles: scopedRecentFiles,
                isBusy: isStreaming,
                focusNonce: composerFocusNonce,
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
                }
            )
            .id(storageKey)
        }
    }
}

// MARK: - Main-Stage-Aligned `/btw` Turn Row (Liquid Glass Prompt Bubble + Step Group Disclosure + Borderless Prose)

private struct OrbitSideQuestionTurnRowView: View, Equatable {
    let turn: OrbitProjectedSideQuestionTurn
    let isLastTurn: Bool
    let scope: OrbitInspectorTabScopeContext
    let cwd: String
    let agentId: String
    let store: OrbitMacAppStore
    let density: OrbitPlatformDensity
    let stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode
    let router: OrbitMacStageActionRouter
    let palette: OrbitPalette

    @State private var hoverState = OrbitTurnHoverState()

    static func == (lhs: OrbitSideQuestionTurnRowView, rhs: OrbitSideQuestionTurnRowView) -> Bool {
        lhs.turn == rhs.turn
            && lhs.isLastTurn == rhs.isLastTurn
            && lhs.scope == rhs.scope
            && lhs.cwd == rhs.cwd
            && lhs.agentId == rhs.agentId
            && lhs.store === rhs.store
            && lhs.density == rhs.density
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.router === rhs.router
            && lhs.palette.isDark == rhs.palette.isDark
    }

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
        let showsFooter = hasAssistantText && !turn.isStreaming

        VStack(alignment: .leading, spacing: 14) {
            if let promptItem = turn.userPromptItem {
                let pres = OrbitMacStageLogic.extractPromptPresentation(from: promptItem)
                if !pres.isEmpty {
                    OrbitMacUserPromptBubble(
                        item: promptItem,
                        presentation: pres,
                        cwd: cwd,
                        density: density,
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
                    density: density,
                    highlightQuery: "",
                    router: router,
                    agentId: agentId,
                    turnIndex: turn.turnIndex,
                    workOrdinal: 0,
                    anchorSeq: Int64(turn.turnIndex + 1),
                    stepDisplayMode: stepDisplayMode
                )
                .equatable()
            }

            if hasAssistantText {
                OrbitInspectorAsyncMarkdownView(
                    markdown: turn.assistantText,
                    density: density,
                    compact: false,
                    store: store,
                    cacheKey: "btw::\(turn.assistantMessage?.id ?? turn.id)::\(turn.assistantText.utf8.count)",
                    scope: scope,
                    streaming: turn.isStreaming,
                    preferLightweightTables: !turn.isStreaming,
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
                }
                .transition(.opacity)
            }
        }
        .frame(height: OrbitStageFooterStyle.buttonSize)
        .animation(.easeOut(duration: 0.14), value: isVisible)
    }
}
