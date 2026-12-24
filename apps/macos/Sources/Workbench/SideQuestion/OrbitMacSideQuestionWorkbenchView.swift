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
    @State var composerFocusNonce: Int = 1
    @State var conversationController = OrbitMacStageConversationController()
    @State var turnAnchorRegistry = OrbitMacStageTurnAnchorRegistry()
    @State var stageActionRouter: OrbitMacStageActionRouter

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
        let initialScope = OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
        self._stageActionRouter = State(initialValue: OrbitInspectorAsyncMarkdownView.makeRouter(store: store, scope: initialScope))
    }

    var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var resolvedThreadKey: String {
        let candidate = (tab?.threadKey ?? threadKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return candidate.isEmpty ? "default" : candidate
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
        let projectedTurns = OrbitSideQuestionTurnProjection.buildTurns(
            messages: messages,
            threadTraceSteps: threadTraceSteps,
            isStreaming: isStreaming,
            threadWriteBlockedReason: writeBlockedReason,
            storageKey: key,
            stepsByEntryId: store.ui.sideQuestionStepsByEntryId,
            writeBlockedByEntryId: store.ui.sideQuestionWriteBlockedByEntryId
        )

        sideQuestionConversationSurface(
            palette: palette,
            scope: scope,
            hostId: hostId,
            agentId: agentId,
            threadKey: tKey,
            storageKey: key,
            turns: projectedTurns,
            scopedRecentFiles: scopedRecentFiles,
            isStreaming: isStreaming
        )
        .background(palette.canvas)
        .onAppear {
            composerFocusNonce &+= 1
        }
        .onChange(of: scope) { _, nextScope in
            stageActionRouter = OrbitInspectorAsyncMarkdownView.makeRouter(store: store, scope: nextScope)
        }
        .onChange(of: key) { _, _ in
            turnAnchorRegistry.removeAll()
            conversationController.isNearBottom = true
            conversationController.visibleTurnWindow = nil
            conversationController.activeVisibleTurnKey = nil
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

        Task { @MainActor in
            await store.askSideQuestionScoped(
                hostId: hostId,
                agentId: agentId,
                threadKey: threadKey,
                question: finalQuestion,
                contextSnippet: nil,
                providerOverride: nil,
                modelOverride: nil,
                attachments: drainedAttachments,
                quotes: drainedQuotes,
                forceFreshFork: false
            )
        }
    }
}
