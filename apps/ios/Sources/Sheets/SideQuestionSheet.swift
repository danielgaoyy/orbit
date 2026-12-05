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
            .navigationTitle("Side Question (/btw)")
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
    @State private var scrollMetrics = SideQuestionScrollMetrics()
    @State private var isPinnedToBottom = true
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
    }

    private var scopeChanges: some Publisher<String, Never> {
        store.$selectedHostId.combineLatest(store.$selectedAgentId, store.$activeCwd)
            .map { host, agent, cwd in "\(host ?? "none")::\(agent ?? "draft::" + cwd)" }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
    }

    private let quickPrompts: [String] = [
        "Summarize the current task state and next steps",
        "Explain the latest error or failure concisely",
        "What edge cases or regressions should we watch for?",
        "Summarize the uncommitted git changes"
    ]

    private var entries: [SideQuestionEntry] {
        sideQuestionState.entries(for: scopeKey)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                        if entries.isEmpty {
                            emptyStateView
                        } else {
                            ForEach(entries) { entry in
                                sideQuestionCard(entry)
                                    .id(entry.id)
                            }
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, OrbitSpacing.md)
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
                    .id(scopeKey)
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
                .onPreferenceChange(SideQuestionScrollKey.self) { metrics in
                    guard let content = metrics.content, let height = metrics.viewportHeight else { return }
                    let grew = content.height > (scrollMetrics.content?.height ?? 0)
                    let shrank = height < (scrollMetrics.viewportHeight ?? height)
                    scrollMetrics = metrics

                    if isPinnedToBottom && (grew || shrank) && !entries.isEmpty {
                        proxy.scrollTo(scopeKey, anchor: .bottom)
                    } else if !grew && !shrank {
                        isPinnedToBottom = content.maxY <= height + 24
                    }
                }
                .onChange(of: scopeKey) { key in
                    proxy.scrollTo(key, anchor: .bottom)
                }
            }

            OrbitHairline()
            inputBar
        }
        .background(palette.canvas.ignoresSafeArea())
        .onAppear {
            rebindDraft(to: store.activeSideQuestionScopeKey)
        }
        .onReceive(scopeChanges) { key in
            guard scopeKey != key, store.activeSideQuestionScopeKey == key else { return }
            scopeKey = key
            draftInput = store.sideQuestionDraft(for: key)
            scrollMetrics = SideQuestionScrollMetrics()
            isPinnedToBottom = true
        }
        .onChange(of: scopeKey) { key in
            guard store.activeSideQuestionScopeKey == key else { return }
            store.hydrateAndWarmSideQuestion()
        }
        .toolbar {
            if let onDismiss {
                if !entries.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        HStack(spacing: 12) {
                            Button("Clear") {
                                guard store.activeSideQuestionScopeKey == scopeKey else { return }
                                store.clearSideQuestions()
                            }
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)

                            Menu {
                                Button("Same Directory") { promoteToSession(worktree: false) }
                                Button("New Git Worktree") { promoteToSession(worktree: true) }
                            } label: {
                                Label("Promote", systemImage: "arrow.up.right.square")
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.primary)
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: onDismiss)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
        }
    }

    private func rebindDraft(to key: String) {
        scopeKey = key
        draftInput = store.sideQuestionDraft(for: key)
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
        store.submitSideQuestion(question)
        draftInput = store.sideQuestionDraft(for: scope)
    }

    private var emptyStateView: some View {
        let scope = scopeKey
        return VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                    Text("Ask a Side Question")
                        .font(OrbitTypography.title)
                        .foregroundStyle(palette.fgPrimary)
                }

                Text("Side thread with full context of this session. Inspects code and runs checks without interrupting or modifying your main run.")
                    .orbitSubheadStyle()
                    .foregroundStyle(palette.fgSecondary)
            }
            .padding(.top, OrbitSpacing.md)

            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                Text("Quick Prompts")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)

                ForEach(quickPrompts, id: \.self) { prompt in
                    Button {
                        sendQuestion(prompt, scope: scope)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.accentSky)
                            Text(prompt)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .background(palette.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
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

                Text(entry.question)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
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
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.danger)
                            } else {
                                Image(systemName: step.status == "blocked" ? "shield.slash" : "checkmark.circle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(step.status == "blocked" ? palette.warning : palette.fgMuted)
                            }
                            Text(step.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                        }
                    }
                }
            }

            if !entry.answer.isEmpty {
                if let blocks = entry.blocks {
                    RichMarkdownView(
                        blocks: blocks,
                        fallbackText: entry.answer,
                        isStreaming: entry.isStreaming,
                        workspaceCwd: store.activeCwd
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
                        Text("Streaming…")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
            } else if entry.isStreaming && entry.error == nil {
                HStack(spacing: 8) {
                    OrbitSpinnerRingView(color: palette.accentSky, size: 12)
                    Text("Thinking…")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 4)
            }

            if !entry.writeBlocks.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.warning)
                        Text(entry.writeBlocks.joined(separator: " · "))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    Button {
                        guard store.activeSideQuestionScopeKey == scopeKey else { return }
                        store.promoteSideQuestionToSession(worktree: false)
                    } label: {
                        Label("Promote to Session to Edit", systemImage: "arrow.up.right")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(palette.subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if entry.isCancelled {
                Text("Stopped")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }

            if let err = entry.error, !err.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                }
            }

            if !entry.isStreaming && !entry.answer.isEmpty {
                HStack(spacing: OrbitSpacing.md) {
                    Button {
                        store.copyAssistantReply(entry.answer)
                    } label: {
                        Label("Copy", systemImage: "square.on.square")
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        guard store.activeSideQuestionScopeKey == scopeKey else { return }
                        if let onPromoteToComposer {
                            onPromoteToComposer(entry)
                        } else {
                            store.promoteSideQuestionToComposer(entry)
                        }
                    } label: {
                        Label("Send to Main Chat", systemImage: "arrow.uturn.left")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }
                .padding(.top, 2)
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

    private var inputBar: some View {
        let scope = scopeKey
        let isStreaming = entries.contains(where: { $0.isStreaming })
        let canSend = !draftInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isStreaming
        return HStack(spacing: OrbitSpacing.sm) {
            TextField("Ask a read-only side question…", text: Binding(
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
                .padding(.vertical, 8)
                .background(palette.subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

            if isStreaming {
                Button {
                    guard store.activeSideQuestionScopeKey == scope else { return }
                    store.cancelSideQuestion()
                } label: {
                    ZStack {
                        Circle()
                            .fill(palette.subtleFill)
                            .frame(width: 34, height: 34)
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(palette.danger)
                            .frame(width: 11, height: 11)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    sendQuestion(draftInput, scope: scope)
                } label: {
                    ZStack {
                        Circle()
                            .fill(canSend ? palette.primary : palette.subtleFill)
                            .frame(width: 34, height: 34)
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(canSend ? palette.onPrimary : palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.sm)
        .background(palette.canvas)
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
