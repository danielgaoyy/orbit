import Combine
import SwiftUI
import UIKit

/// Desktop `/btw` Side Question experience — non-blocking read-only side Q&A
/// with quick prompts, streaming Markdown rendering, Copy, and "Send to main chat".
struct SideQuestionSheet: View {
    let store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SideQuestionPanel(
                store: store,
                onPromoteToComposer: { entry in
                    let scope = store.activeSideQuestionScopeKey
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        guard store.activeSideQuestionScopeKey == scope else { return }
                        store.promoteSideQuestionToComposer(entry)
                    }
                },
                onDismiss: { dismiss() }
            )
            .navigationTitle(OrbitL10n.tr("Side Question (/btw)"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct SideQuestionPanel: View {
    let store: OrbitIosStore
    @ObservedObject private var sideQuestionState: OrbitSideQuestionState
    private let onPromoteToComposer: ((SideQuestionEntry) -> Void)?
    private let onDismiss: (() -> Void)?

    @Environment(\.orbitPalette) private var palette
    @State private var scopeKey: String
    @State private var draftInput: String
    @State private var canUseWorktree: Bool
    @State private var scrollTracker = SideQuestionScrollTracker()
    @State private var isPinnedToBottom = true
    @State private var isClearConfirmPresented = false
    @Namespace private var scrollSpace

    init(
        store: OrbitIosStore,
        onPromoteToComposer: ((SideQuestionEntry) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.store = store
        self.onPromoteToComposer = onPromoteToComposer
        self.onDismiss = onDismiss
        self._sideQuestionState = ObservedObject(wrappedValue: store.sideQuestionState)
        let key = store.activeSideQuestionScopeKey
        self._scopeKey = State(initialValue: key)
        self._draftInput = State(initialValue: store.sideQuestionDraft(for: key))
        self._canUseWorktree = State(initialValue: store.isActiveFolderGitRepo())
    }

    private var quickPrompts: [String] {
        [
            OrbitL10n.tr("Summarize the current task state and next steps"),
            OrbitL10n.tr("Explain the latest error or failure concisely"),
            OrbitL10n.tr("What edge cases or regressions should we watch for?"),
            OrbitL10n.tr("Summarize the uncommitted git changes")
        ]
    }

    private var bottomAnchorId: String {
        "\(scopeKey)::bottom"
    }

    private func syncScopeKeyIfNeeded() {
        canUseWorktree = store.isActiveFolderGitRepo()
        let key = store.activeSideQuestionScopeKey
        guard scopeKey != key else { return }
        scopeKey = key
        draftInput = store.sideQuestionDraft(for: key)
        scrollTracker.reset()
        isPinnedToBottom = true
    }

    var body: some View {
        let currentEntries = sideQuestionState.entries(for: scopeKey)
        let isStreaming = currentEntries.contains(where: { $0.isStreaming })

        VStack(spacing: 0) {
            if onDismiss == nil && !currentEntries.isEmpty {
                inspectorActionStrip(canUseWorktree: canUseWorktree)
                OrbitHairline()
            }

            ScrollViewReader { proxy in
                scrollContent(entries: currentEntries, proxy: proxy)
                    .onChange(of: scopeKey) { _, key in
                        proxy.scrollTo("\(key)::bottom", anchor: .bottom)
                    }
            }

            OrbitHairline()
            inputBar(isStreaming: isStreaming)
        }
        .background(palette.canvas.ignoresSafeArea())
        .onAppear {
            rebindDraft(to: store.activeSideQuestionScopeKey)
        }
        .onReceive(store.$selectedHostId.removeDuplicates().dropFirst()) { _ in
            syncScopeKeyIfNeeded()
        }
        .onReceive(store.$selectedAgentId.removeDuplicates().dropFirst()) { _ in
            syncScopeKeyIfNeeded()
        }
        .onReceive(store.$activeCwd.removeDuplicates().dropFirst()) { _ in
            syncScopeKeyIfNeeded()
        }
        .onReceive(store.$isGitRepoCache) { _ in
            let next = store.isActiveFolderGitRepo()
            if canUseWorktree != next { canUseWorktree = next }
        }
        .onReceive(store.$hostDetailsByHostId) { _ in
            let next = store.isActiveFolderGitRepo()
            if canUseWorktree != next { canUseWorktree = next }
        }
        .onChange(of: scopeKey) { _, key in
            guard store.activeSideQuestionScopeKey == key else { return }
            store.hydrateAndWarmSideQuestion()
        }
        .confirmationDialog(
            OrbitL10n.tr("Clear side questions?"),
            isPresented: $isClearConfirmPresented,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Clear"), role: .destructive) {
                guard store.activeSideQuestionScopeKey == scopeKey else { return }
                OrbitHaptics.trigger(.warning)
                store.clearSideQuestions()
                scrollTracker.reset()
                isPinnedToBottom = true
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("This removes all side Q&A messages in this thread."))
        }
        .toolbar {
            if let onDismiss {
                if !currentEntries.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Section(OrbitL10n.tr("Promote to Session")) {
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    promoteToSession(worktree: false)
                                } label: {
                                    Label(OrbitL10n.tr("Same Directory"), systemImage: "folder")
                                }
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    promoteToSession(worktree: true)
                                } label: {
                                    Label(OrbitL10n.tr("New Git Worktree"), systemImage: "arrow.triangle.branch")
                                }
                                .disabled(!canUseWorktree)
                            }
                            Section {
                                Button(role: .destructive) {
                                    OrbitHaptics.trigger(.selection)
                                    isClearConfirmPresented = true
                                } label: {
                                    Label(OrbitL10n.tr("Clear"), systemImage: "trash")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(OrbitTypography.icon)
                                .foregroundStyle(palette.fgPrimary)
                                .orbitHitTarget()
                        }
                        .accessibilityLabel(OrbitL10n.tr("Side Question Actions"))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        OrbitHaptics.trigger(.selection)
                        onDismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
        }
    }

    @ViewBuilder
    private func scrollContent(entries currentEntries: [SideQuestionEntry], proxy: ScrollViewProxy) -> some View {
        let anchorId = bottomAnchorId
        let hasEntries = !currentEntries.isEmpty

        if #available(iOS 18.0, *) {
            ScrollView(.vertical, showsIndicators: true) {
                entriesList(currentEntries, anchorId: anchorId)
            }
            .scrollDismissesKeyboard(.interactively)
            .orbitSoftScrollEdgeEffect()
            .onScrollGeometryChange(for: SideQuestionScrollSnapshot.self) { geo in
                let contentHeight = geo.contentSize.height.rounded()
                let viewportHeight = geo.visibleRect.height.rounded()
                let isNearBottom = contentHeight <= viewportHeight + 24
                    || geo.visibleRect.maxY >= contentHeight - 24
                return SideQuestionScrollSnapshot(
                    contentHeight: contentHeight,
                    viewportHeight: viewportHeight,
                    isNearBottom: isNearBottom
                )
            } action: { oldValue, newValue in
                let grew = newValue.contentHeight > oldValue.contentHeight
                let shrank = newValue.viewportHeight < oldValue.viewportHeight
                if isPinnedToBottom && (grew || shrank) && hasEntries {
                    proxy.scrollTo(anchorId, anchor: .bottom)
                } else if !grew && !shrank && isPinnedToBottom != newValue.isNearBottom {
                    isPinnedToBottom = newValue.isNearBottom
                }
            }
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                entriesList(currentEntries, anchorId: anchorId)
                    .background {
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: SideQuestionScrollKey.self,
                                value: SideQuestionScrollMetrics(
                                    content: geo.frame(in: .named(scrollSpace))
                                )
                            )
                        }
                    }
            }
            .coordinateSpace(name: scrollSpace)
            .background {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: SideQuestionScrollKey.self,
                        value: SideQuestionScrollMetrics(viewportHeight: geo.size.height)
                    )
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .orbitSoftScrollEdgeEffect()
            .onPreferenceChange(SideQuestionScrollKey.self) { metrics in
                guard let content = metrics.content, let height = metrics.viewportHeight else { return }
                let (grew, shrank) = scrollTracker.record(contentHeight: content.height, viewportHeight: height)
                if isPinnedToBottom && (grew || shrank) && hasEntries {
                    proxy.scrollTo(anchorId, anchor: .bottom)
                } else if !grew && !shrank {
                    let nextPinned = content.maxY <= height + 24
                    if isPinnedToBottom != nextPinned {
                        isPinnedToBottom = nextPinned
                    }
                }
            }
        }
    }

    private func entriesList(_ currentEntries: [SideQuestionEntry], anchorId: String) -> some View {
        LazyVStack(alignment: .leading, spacing: OrbitSpacing.md) {
            if currentEntries.isEmpty {
                emptyStateView
            } else {
                ForEach(currentEntries) { entry in
                    sideQuestionCard(entry)
                        .id(entry.id)
                }
                Color.clear
                    .frame(height: 1)
                    .id(anchorId)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.md)
    }

    private func inspectorActionStrip(canUseWorktree: Bool) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Menu {
                Section(OrbitL10n.tr("Promote to Session")) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        promoteToSession(worktree: false)
                    } label: {
                        Label(OrbitL10n.tr("Same Directory"), systemImage: "folder")
                    }
                    Button {
                        OrbitHaptics.trigger(.selection)
                        promoteToSession(worktree: true)
                    } label: {
                        Label(OrbitL10n.tr("New Git Worktree"), systemImage: "arrow.triangle.branch")
                    }
                    .disabled(!canUseWorktree)
                }
            } label: {
                Label(OrbitL10n.tr("Promote"), systemImage: "arrow.up.right.square")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.primary)
                    .padding(.vertical, 10)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }

            Spacer(minLength: OrbitSpacing.sm)

            Button(role: .destructive) {
                OrbitHaptics.trigger(.selection)
                isClearConfirmPresented = true
            } label: {
                Label(OrbitL10n.tr("Clear"), systemImage: "trash")
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.vertical, 10)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .background(palette.canvas)
    }

    private func rebindDraft(to key: String) {
        scopeKey = key
        draftInput = store.sideQuestionDraft(for: key)
        canUseWorktree = store.isActiveFolderGitRepo()
        scrollTracker.reset()
        isPinnedToBottom = true
        store.hydrateAndWarmSideQuestion()
    }

    private func promoteToSession(worktree: Bool) {
        guard store.activeSideQuestionScopeKey == scopeKey else { return }
        onDismiss?()
        store.promoteSideQuestionToSession(worktree: worktree)
    }

    private func sendQuestion(_ text: String, scope: String) {
        guard store.activeSideQuestionScopeKey == scope else { return }
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        OrbitHaptics.trigger(.action)
        isPinnedToBottom = true
        store.submitSideQuestion(question)
        draftInput = store.sideQuestionDraft(for: scope)
    }

    private var emptyStateView: some View {
        let scope = scopeKey
        return VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(OrbitTypography.icon)
                        .foregroundStyle(palette.accentSky)
                        .accessibilityHidden(true)
                    Text(OrbitL10n.tr("Ask a Side Question"))
                        .font(OrbitTypography.title)
                        .foregroundStyle(palette.fgPrimary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)

                Text(OrbitL10n.tr("Side thread with full context of this session. Inspects code and runs checks without interrupting or modifying your main run."))
                    .orbitSubheadStyle()
                    .foregroundStyle(palette.fgSecondary)
            }
            .padding(.top, OrbitSpacing.md)

            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("Quick Prompts"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityAddTraits(.isHeader)

                ForEach(quickPrompts, id: \.self) { prompt in
                    Button {
                        sendQuestion(prompt, scope: scope)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.accentSky)
                                .accessibilityHidden(true)
                            Text(prompt)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 11)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .background(palette.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func sideQuestionCard(_ entry: SideQuestionEntry) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(alignment: .top, spacing: 8) {
                Text("Q")
                    .font(OrbitTypography.meta(.bold))
                    .foregroundStyle(palette.accentSky)
                    .frame(width: 20, height: 20)
                    .background(palette.accentSky.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)

                Text(entry.question)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .accessibilityLabel(OrbitL10n.fmt("Question: %@", entry.question))
            }

            OrbitHairline()

            if !entry.steps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(entry.steps) { step in
                        HStack(spacing: 6) {
                            if step.status == "running" {
                                OrbitSpinnerRingView(color: palette.accentSky, size: 10)
                            } else if step.status == "failed" {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(palette.danger)
                                    .accessibilityHidden(true)
                            } else {
                                Image(systemName: step.status == "blocked" ? "shield.slash" : "checkmark.circle")
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(step.status == "blocked" ? palette.warning : palette.fgMuted)
                                    .accessibilityHidden(true)
                            }
                            Text(step.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            if !entry.answer.isEmpty {
                if let blocks = entry.blocks {
                    let blockVersion = "btw-\(entry.isStreaming ? "s" : "f")-\(blocks.count)-\(entry.answer.utf8.count)"
                    RichMarkdownView(
                        blocks: blocks,
                        fallbackText: entry.answer,
                        isStreaming: entry.isStreaming,
                        workspaceCwd: store.activeCwd,
                        mediaHostId: store.selectedHostId,
                        rowKey: "btw::\(scopeKey)::\(entry.id)",
                        blockVersion: blockVersion,
                        onOpenFileLink: { target in
                            let hostId = store.selectedHostId
                            let rootCwd = store.activeCwd
                            onDismiss?()
                            store.openWorkspaceFiles(
                                initialPath: target.path,
                                line: target.line,
                                endLine: target.endLine,
                                hostId: hostId,
                                rootCwd: rootCwd
                            )
                        }
                    )
                } else {
                    Text(entry.answer)
                        .font(OrbitTypography.body(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }

                if entry.isStreaming {
                    HStack(spacing: 6) {
                        PulsingDotView(color: palette.accentSky, size: 5.5)
                        Text(OrbitL10n.tr("Streaming…"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else if entry.isStreaming && entry.error == nil {
                HStack(spacing: 8) {
                    OrbitSpinnerRingView(color: palette.accentSky, size: 12)
                    Text(OrbitL10n.tr("Thinking…"))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }

            if !entry.writeBlocks.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                        Text(entry.writeBlocks.joined(separator: " · "))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .accessibilityElement(children: .combine)

                    Button {
                        OrbitHaptics.trigger(.selection)
                        promoteToSession(worktree: false)
                    } label: {
                        Label(OrbitL10n.tr("Promote to Session to Edit"), systemImage: "arrow.up.right")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.vertical, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(palette.subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if entry.isCancelled {
                Text(OrbitL10n.tr("Stopped"))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }

            if let err = entry.error, !err.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.danger)
                        .accessibilityHidden(true)
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                }
                .accessibilityElement(children: .combine)
            }

            if !entry.isStreaming && !entry.answer.isEmpty {
                HStack(spacing: OrbitSpacing.md) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.copyAssistantReply(entry.answer)
                    } label: {
                        Label(OrbitL10n.tr("Copy"), systemImage: "square.on.square")
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.vertical, 10)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Copy answer"))

                    Button {
                        guard store.activeSideQuestionScopeKey == scopeKey else { return }
                        OrbitHaptics.trigger(.selection)
                        if let onPromoteToComposer {
                            onPromoteToComposer(entry)
                        } else {
                            store.promoteSideQuestionToComposer(entry)
                        }
                    } label: {
                        Label(OrbitL10n.tr("Send to Main Chat"), systemImage: "arrow.uturn.left")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.vertical, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)
                }
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func inputBar(isStreaming: Bool) -> some View {
        let scope = scopeKey
        let canSend = !draftInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isStreaming
        return HStack(alignment: .bottom, spacing: OrbitSpacing.xs) {
            TextField(OrbitL10n.tr("Ask a read-only side question…"), text: Binding(
                get: { draftInput },
                set: { text in
                    store.setSideQuestionDraft(text, for: scope)
                    if scopeKey == scope { draftInput = text }
                }
            ), axis: .vertical)
            .lineLimit(1...4)
            .font(OrbitTypography.body(.regular))
            .foregroundStyle(palette.fgPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(palette.subtleFill)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

            if isStreaming {
                Button {
                    guard store.activeSideQuestionScopeKey == scope else { return }
                    OrbitHaptics.trigger(.action)
                    store.cancelSideQuestion()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.danger)
                        .frame(width: 32, height: 32)
                        .background(palette.subtleFill, in: Circle())
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Stop"))
            } else {
                Button {
                    sendQuestion(draftInput, scope: scope)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(OrbitTypography.iconSmall.weight(.semibold))
                        .foregroundStyle(canSend ? palette.onPrimary : palette.fgMuted)
                        .frame(width: 32, height: 32)
                        .background(canSend ? palette.primary : palette.subtleFill, in: Circle())
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel(OrbitL10n.tr("Send"))
            }
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.sm)
        .background(palette.canvas)
    }
}

private struct SideQuestionScrollSnapshot: Equatable, Sendable {
    var contentHeight: CGFloat
    var viewportHeight: CGFloat
    var isNearBottom: Bool
}

private final class SideQuestionScrollTracker {
    private var lastContentHeight: CGFloat?
    private var lastViewportHeight: CGFloat?

    func record(contentHeight: CGFloat, viewportHeight: CGFloat) -> (grew: Bool, shrank: Bool) {
        let grew = contentHeight > (lastContentHeight ?? 0) + 0.5
        let shrank = viewportHeight < (lastViewportHeight ?? viewportHeight) - 0.5
        lastContentHeight = contentHeight
        lastViewportHeight = viewportHeight
        return (grew, shrank)
    }

    func reset() {
        lastContentHeight = nil
        lastViewportHeight = nil
    }
}

private struct SideQuestionScrollMetrics: Equatable {
    var content: CGRect?
    var viewportHeight: CGFloat?
}

private struct SideQuestionScrollKey: PreferenceKey {
    static let defaultValue = SideQuestionScrollMetrics()

    static func reduce(value: inout SideQuestionScrollMetrics, nextValue: () -> SideQuestionScrollMetrics) {
        let next = nextValue()
        value.content = next.content ?? value.content
        value.viewportHeight = next.viewportHeight ?? value.viewportHeight
    }
}
