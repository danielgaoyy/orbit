import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import SwiftUI

// MARK: - Sticky-Bottom Tracking Preference Key (macOS 14+ Safe)

private struct OrbitSideQuestionBottomMaxYKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Side Question Transcript, Empty Prompts, Bubbles & Trace Cards

extension OrbitMacSideQuestionWorkbenchView {
    private static let scrollCoordinateSpaceName = "orbitSideQuestionScrollSpace"

    @ViewBuilder
    func sideQuestionTranscriptScrollView(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        scopedStageStore: OrbitStageStore?,
        hostId: String,
        agentId: String,
        threadKey: String,
        storageKey: String,
        messages: [OrbitSideQuestionMessage],
        threadTraceSteps: [OrbitSideQuestionTraceStep],
        isStreaming: Bool,
        writeBlockedReason: String?,
        promotePromptText: String?,
        latestAssistantId: String?,
        hasAssistantBubbleForInFlightTurn: Bool
    ) -> some View {
        ScrollViewReader { scrollProxy in
            ZStack(alignment: .bottom) {
                GeometryReader { viewportGeo in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if messages.isEmpty && !isStreaming {
                                emptySideQuestionPrompts(
                                    palette: palette,
                                    scope: scope,
                                    scopedStageStore: scopedStageStore,
                                    hostId: hostId,
                                    agentId: agentId,
                                    threadKey: threadKey,
                                    storageKey: storageKey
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
                                            threadStorageKey: storageKey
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
                                           !byEntry.isEmpty
                                        {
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
                                        threadKey: threadKey,
                                        palette: palette
                                    )
                                    .id(msg.id)
                                }

                                if isStreaming && !hasAssistantBubbleForInFlightTurn {
                                    VStack(alignment: .leading, spacing: 8) {
                                        if !threadTraceSteps.isEmpty {
                                            sideQuestionTraceCard(
                                                steps: threadTraceSteps,
                                                isStreaming: true,
                                                scope: scope,
                                                palette: palette,
                                                entryTraceKey: "pending::\(storageKey)"
                                            )
                                        }
                                        HStack(spacing: 6) {
                                            OrbitMacActivitySpinner(.inline)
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
                                    .id("inflight-\(storageKey)")
                                }
                            }

                            Color.clear
                                .frame(height: 1)
                                .background(
                                    GeometryReader { bottomGeo in
                                        Color.clear.preference(
                                            key: OrbitSideQuestionBottomMaxYKey.self,
                                            value: bottomGeo.frame(in: .named(Self.scrollCoordinateSpaceName)).maxY
                                        )
                                    }
                                )
                                .id("bottom-\(storageKey)")
                        }
                        .padding(12)
                    }
                    .coordinateSpace(name: Self.scrollCoordinateSpaceName)
                    .onAppear {
                        scrollViewportHeight = viewportGeo.size.height
                    }
                    .onChange(of: viewportGeo.size.height) { _, nextH in
                        scrollViewportHeight = nextH
                    }
                    .onPreferenceChange(OrbitSideQuestionBottomMaxYKey.self) { bottomMaxY in
                        guard scrollViewportHeight > 20 else { return }
                        let pinned = bottomMaxY <= (scrollViewportHeight + 44)
                        if pinned != isPinnedToBottom {
                            isPinnedToBottom = pinned
                        }
                    }
                    .onChange(of: messages.last?.id) { _, lastId in
                        guard isPinnedToBottom, let lastId else { return }
                        scrollProxy.scrollTo(lastId, anchor: .bottom)
                    }
                    .onChange(of: messages.last?.text.utf8.count ?? 0) { _, _ in
                        guard isPinnedToBottom else { return }
                        if let lastId = messages.last?.id {
                            scrollProxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }

                if !isPinnedToBottom && (!messages.isEmpty || isStreaming) {
                    Button {
                        isPinnedToBottom = true
                        if let lastId = messages.last?.id {
                            scrollProxy.scrollTo(lastId, anchor: .bottom)
                        } else {
                            scrollProxy.scrollTo("bottom-\(storageKey)", anchor: .bottom)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 11, weight: .semibold))
                            Text(OrbitL10n.tr("Latest"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .orbitLiquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 10)
                }
            }
        }
    }

    // MARK: - Context-Aware Empty Prompts (Scoped to `scope.sessionScope`)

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

        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Ask a read-only side question without interrupting the active turn."))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgMuted)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(suggestions, id: \.self) { prompt in
                    Button {
                        isPinnedToBottom = true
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
    func sideQuestionMessageBubble(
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
                        sendAnswerToScopedMainSession(msg.text, scope: scope)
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
                            OrbitMacActivitySpinner(.inline)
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
                        scope: scope,
                        streaming: isTurnStreaming
                    )
                }
            }
        }
        .padding(msg.isUser ? 12 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(OrbitSideQuestionBubbleSurfaceModifier(isUser: msg.isUser, codeFill: palette.code, hairline: palette.hairline))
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

    @ViewBuilder
    func sideQuestionTraceCard(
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
                        OrbitMacActivitySpinner(.inline)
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
                                       locations[0].displayText == trimmedDetail || locations[0].path == trimmedDetail
                                    {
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
    func stepIcon(for step: OrbitSideQuestionTraceStep, palette: OrbitPalette) -> some View {
        if step.isRunning {
            OrbitMacActivitySpinner(.inline)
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
}

private struct OrbitSideQuestionBubbleSurfaceModifier: ViewModifier {
    let isUser: Bool
    let codeFill: Color
    let hairline: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        if isUser {
            content
                .orbitLiquidGlassSurface(cornerRadius: 14, interactive: false)
        } else {
            content
                .background(
                    codeFill,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(hairline, lineWidth: 0.5)
                )
        }
    }
}
