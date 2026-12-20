import Combine
import SwiftUI

/// Desktop `StageOverviewPanel` parity — Session Summary, Quick Actions, Subagents,
/// Live Background Tasks (with elapsed ticker, log open, stop), and Touched Files.
struct SessionOverviewSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        NavigationStack {
            SessionOverviewPanel(
                store: store,
                onNavigateAction: { dismiss() }
            )
            .navigationTitle(OrbitL10n.tr("Session Overview"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
        }
    }
}

struct SessionOverviewPanel: View {
    @ObservedObject var store: OrbitIosStore
    var onNavigateAction: (() -> Void)? = nil

    @Environment(\.orbitPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var expandedTaskIds: Set<String> = []
    @State var pendingOutlineJump: OutlineItem?
    @State var outlineError: String?
    @State var cachedOutlineKey: OutlineCacheKey?
    @State var cachedOutlineItems: [OutlineItem] = []
    @State var cachedInsights: FfiSessionInsights? = nil
    @State var cachedIsOutlinePartial: Bool = false
    @State var pendingStopTask: FfiSessionBackgroundTask?
    @State var isStopTaskConfirmPresented = false

    struct ManagedSubagentRow: Identifiable {
        let index: Int
        let hostId: String
        let agent: FfiAgentCard
        var id: String { "\(hostId)::\(agent.agentId)" }
    }

    struct TouchedFileRow: Identifiable {
        let id: String
        let index: Int
        let file: FfiSessionTouchedFile
    }

    struct OutlineCacheKey: Equatable {
        let hostId: String
        let agentId: String?
        let windowStartTurnIndex: UInt32
        let outlineCount: Int
        let firstOutlineSeq: UInt64?
        let lastOutlineSeq: UInt64?
        let lastOutlinePreviewCount: Int
        let turnsCount: Int
        let firstTurnKey: String?
        let lastTurnKey: String?
        let lastTurnPromptSeq: UInt64?
    }

    struct OutlineItem: Identifiable, Equatable {
        let turnKey: String?
        let seq: UInt64?
        let index: Int
        let preview: String

        var id: String {
            if let seq, seq > 0 { return "seq-\(seq)" }
            return turnKey ?? "prompt-\(index)"
        }
    }

    init(store: OrbitIosStore, onNavigateAction: (() -> Void)? = nil) {
        self.store = store
        self.onNavigateAction = onNavigateAction
    }

    private func computeCurrentOutlineCacheKey() -> OutlineCacheKey? {
        let stageState = store.stageState
        guard let stage = stageState.agentStage else { return nil }
        let prompts = stage.insights.outlinePrompts
        let lastTurnPromptSeq: UInt64? = {
            if case let .userPrompt(seq, _, _, _, _, _, _, _, _)? = stage.turns.last?.userPrompt {
                return seq
            }
            return nil
        }()
        return OutlineCacheKey(
            hostId: stage.hostId,
            agentId: stage.agent?.agentId,
            windowStartTurnIndex: stageState.windowStartTurnIndex,
            outlineCount: prompts.count,
            firstOutlineSeq: prompts.first?.seq,
            lastOutlineSeq: prompts.last?.seq,
            lastOutlinePreviewCount: prompts.last?.preview.count ?? 0,
            turnsCount: stage.turns.count,
            firstTurnKey: stage.turns.first?.key,
            lastTurnKey: stage.turns.last?.key,
            lastTurnPromptSeq: lastTurnPromptSeq
        )
    }

    private func computeTurnOutlineItems() -> [OutlineItem] {
        let stageState = store.stageState
        guard let stage = stageState.agentStage else { return [] }
        if !stage.insights.outlinePrompts.isEmpty {
            return stage.insights.outlinePrompts.enumerated().map { index, prompt in
                OutlineItem(turnKey: nil, seq: prompt.seq, index: index + 1, preview: prompt.preview)
            }
        }
        return stage.turns.enumerated().compactMap { index, turn in
            guard case let .userPrompt(seq, _, text, displayText, slashDirective, _, _, _, _)? = turn.userPrompt else {
                return nil
            }
            let source = OrbitAgentLogic.resolvedUserPromptText(
                displayText: displayText, slashDirective: slashDirective, rawText: text
            )
            let preview = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !preview.isEmpty else { return nil }
            return OutlineItem(
                turnKey: turn.key, seq: seq,
                index: Int(stageState.windowStartTurnIndex) + index + 1, preview: preview
            )
        }
    }

    private func syncOverviewFromStageState() {
        let stageState = store.stageState
        cachedInsights = stageState.agentStage?.insights
        cachedIsOutlinePartial = stageState.effectiveHasOlderHistory
            || (stageState.agentStage?.insights.outlinePrompts.isEmpty == true && stageState.windowStartTurnIndex > 0)
        let key = computeCurrentOutlineCacheKey()
        if cachedOutlineKey != key {
            cachedOutlineKey = key
            cachedOutlineItems = computeTurnOutlineItems()
        }
    }

    private var managedSubagents: [(hostId: String, agent: FfiAgentCard)] {
        store.activeManagedSubagentsWithHost.filter { !store.isSubagentArchived(kind: "managed", id: $0.agent.agentId) }
    }

    private var providerSubagents: [FfiProviderSubagentDescriptor] {
        store.activeProviderSubagents.filter { !store.isSubagentArchived(kind: "native", id: $0.subagentId) }
    }

    private func standaloneInsightSubagents(
        managed: [(hostId: String, agent: FfiAgentCard)],
        native: [FfiProviderSubagentDescriptor]
    ) -> [FfiSessionSubagentEntry] {
        let managedIds = Set(managed.map(\.agent.agentId))
        let archivedManagedIds = store.archivedManagedSubagentIds
        let nativeIds = Set(native.map(\.subagentId))
        let managedTitles = Set(managed.map { $0.agent.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        return (cachedInsights?.subagents ?? []).filter { entry in
            if let childId = entry.childAgentId, !childId.isEmpty {
                let entryHost = entry.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
                let isArchivedOnEntryHost = (entryHost.map { !$0.isEmpty && store.isSubagentArchived(kind: "managed", id: childId, hostId: $0) }) ?? false
                if managedIds.contains(childId)
                    || archivedManagedIds.contains(childId)
                    || store.isSubagentArchived(kind: "managed", id: childId)
                    || isArchivedOnEntryHost {
                    return false
                }
            }
            if let providerId = entry.providerSubagentId, !providerId.isEmpty {
                if nativeIds.contains(providerId)
                    || store.isSubagentArchived(kind: "native", id: providerId) {
                    return false
                }
            }
            let normRole = entry.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normRole.isEmpty && managedTitles.contains(normRole) && (entry.childAgentId ?? "").isEmpty {
                return false
            }
            return true
        }
    }

    private func scrollToOverviewSection(
        _ section: OrbitStageActivityPrimarySection,
        using proxy: ScrollViewProxy,
        hasSubagents: Bool,
        hasTasks: Bool
    ) {
        store.overviewFocusSection = nil
        let canScroll: Bool = switch section {
        case .subagents: hasSubagents
        case .tasks: hasTasks
        case .goals: false
        }
        guard canScroll else { return }
        DispatchQueue.main.async {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                proxy.scrollTo(section, anchor: .top)
            }
        }
    }

    var body: some View {
        let outline = cachedOutlineItems
        let managed = managedSubagents
        let native = providerSubagents
        let standaloneInsights = standaloneInsightSubagents(managed: managed, native: native)
        let tasks = cachedInsights?.backgroundTasks ?? []
        let files = cachedInsights?.touchedFiles ?? []

        ScrollViewReader { scrollProxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    if let agent = store.activeAgent {
                        sessionSummaryCard(agent)
                    }

                    if let usage = store.activeSessionUsage, usage.turns > 0 {
                        sessionUsageCard(usage)
                    }

                    if !managed.isEmpty || !native.isEmpty || !standaloneInsights.isEmpty {
                        subagentsSection(managed: managed, native: native, standaloneInsights: standaloneInsights)
                            .id(OrbitStageActivityPrimarySection.subagents)
                    }

                    quickActionsSection

                    if !outline.isEmpty {
                        turnOutlineSection(outline)
                    }

                    if !tasks.isEmpty {
                        backgroundTasksSection(tasks)
                            .id(OrbitStageActivityPrimarySection.tasks)
                    }

                    if !files.isEmpty {
                        touchedFilesSection(files)
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .orbitSoftScrollEdgeEffect()
            .onAppear {
                if let focus = store.overviewFocusSection {
                    scrollToOverviewSection(focus, using: scrollProxy, hasSubagents: !managed.isEmpty || !native.isEmpty || !standaloneInsights.isEmpty, hasTasks: !tasks.isEmpty)
                }
            }
            .onChange(of: store.overviewFocusSection) { _, focus in
                if let focus {
                    scrollToOverviewSection(focus, using: scrollProxy, hasSubagents: !managed.isEmpty || !native.isEmpty || !standaloneInsights.isEmpty, hasTasks: !tasks.isEmpty)
                }
            }
        }
        .background((palette.isDark ? palette.canvas : palette.drawer).ignoresSafeArea())
        .onAppear {
            syncOverviewFromStageState()
            store.refreshActiveSessionUsage()
        }
        // Coarse-grained subscription: only refreshes on overview summary / insights / outline changes
        // (eliminates 30Hz re-renders during streaming assistant prose deltas).
        .onReceive(store.stageState.$overviewSummaryVersion.removeDuplicates()) { _ in
            syncOverviewFromStageState()
        }
        .confirmationDialog(
            OrbitL10n.tr("Stop background task?"),
            isPresented: $isStopTaskConfirmPresented,
            titleVisibility: .visible,
            presenting: pendingStopTask
        ) { task in
            Button(OrbitL10n.tr("Stop Task"), role: .destructive) {
                store.stopBackgroundTask(task)
                pendingStopTask = nil
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingStopTask = nil
            }
        } message: { _ in
            Text(OrbitL10n.tr("Stopping this task interrupts the currently running agent."))
        }
        .task(id: pendingOutlineJump) {
            guard let item = pendingOutlineJump else { return }
            await jumpToOutlineItem(item)
        }
        .onChange(of: store.hostSelectionEpoch) {
            resetSessionActions()
            syncOverviewFromStageState()
        }
        .onChange(of: store.selectedAgentId) {
            resetSessionActions()
            syncOverviewFromStageState()
        }
    }

    private func resetSessionActions() {
        pendingOutlineJump = nil
        outlineError = nil
        isStopTaskConfirmPresented = false
        pendingStopTask = nil
    }

    private func jumpToOutlineItem(_ item: OutlineItem) async {
        let stageState = store.stageState
        guard let hostId = store.selectedHostId, let agentId = store.selectedAgentId else {
            outlineError = OrbitL10n.tr("No session selected")
            pendingOutlineJump = nil
            return
        }
        let generation = store.stageSelectionGeneration
        func isCurrent() -> Bool {
            !Task.isCancelled && pendingOutlineJump == item && store.stageSelectionGeneration == generation
                && store.selectedHostId == hostId && store.selectedAgentId == agentId
        }

        while isCurrent() {
            if let stage = stageState.agentStage, stage.hostId == hostId, stage.agent?.agentId == agentId,
               let turn = stage.turns.first(where: { turn in
                   if let key = item.turnKey { return turn.key == key }
                   guard let seq = item.seq, seq > 0 else { return false }
                   if case let .userPrompt(promptSeq, _, _, _, _, _, _, _, _)? = turn.userPrompt {
                       return promptSeq == seq
                   }
                   return turn.anchorSeq == seq
               }) {
                store.keepStageScrolledToTop = false
                store.jumpToTurnKey = turn.key
                pendingOutlineJump = nil
                onNavigateAction?()
                return
            }

            guard let seq = item.seq, seq > 0,
                  seq < stageState.effectiveOldestLoadedSeq,
                  stageState.effectiveHasOlderHistory else { break }
            let oldest = stageState.effectiveOldestLoadedSeq
            let result = await store.loadOlderStagePrependParity(localPageSize: 40, remoteEventStep: 200)
            guard isCurrent() else { return }
            if stageState.effectiveOldestLoadedSeq < oldest { continue }
            if result == .fallbackDispatched || (result == .skipped && stageState.isLoadingOlderTurns) {
                for _ in 0..<20 {
                    do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                    guard isCurrent() else { return }
                    if stageState.effectiveOldestLoadedSeq < oldest { break }
                }
                if stageState.effectiveOldestLoadedSeq < oldest { continue }
            }
            break
        }

        guard isCurrent() else { return }
        pendingOutlineJump = nil
        outlineError = OrbitL10n.tr("Could not load this turn. Tap it to retry.")
    }

    // MARK: - 1. Session Summary + AI Sparkle + Unified Rename

    private func sessionSummaryCard(_ agent: FfiAgentCard) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: 8) {
                OrbitProviderIcon(provider: agent.provider, size: 15)
                    .accessibilityHidden(true)

                Text(agent.title.isEmpty ? OrbitL10n.tr("Untitled Session") : agent.title)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                Button {
                    store.summarizeAgent(agent.agentId, hostId: store.selectedHostId)
                } label: {
                    Image(systemName: "sparkles")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.accentViolet)
                        .frame(width: 30, height: 30)
                        .background(palette.accentViolet.opacity(0.12), in: Circle())
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("AI Summarize Session"))

                if let hid = store.selectedHostId {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.renameTarget = .agent(
                            hostId: hid,
                            agentId: agent.agentId,
                            currentTitle: agent.title,
                            currentHandle: agent.handle
                        )
                    } label: {
                        Image(systemName: "pencil")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 30, height: 30)
                            .background(palette.subtleFill, in: Circle())
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Rename Session"))
                }
            }

            if let summary = agent.taskSummary, !summary.isEmpty {
                Text(summary)
                    .orbitMetaStyle()
                    .foregroundStyle(palette.fgSecondary)
            }

            HStack(spacing: 6) {
                if let hid = store.selectedHostId {
                    let tone = store.overviewBadgeTone(forAgent: agent, hostId: hid)
                    if tone != .none {
                        Circle()
                            .fill(overviewToneColor(tone))
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
                }
                metaPill(OrbitFormatters.localizedStatusLabel(agent.statusLabel))
                if let branch = agent.worktreeBranch ?? store.activeGitBranch, !branch.isEmpty {
                    metaPill(branch, icon: "arrow.triangle.branch")
                }
                if let handle = agent.handle, !handle.isEmpty {
                    metaPill("@\(handle)")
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

    private func sessionUsageCard(_ usage: SessionUsage) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.tr("Session Usage"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            let totalInputTokens = usage.inputTokens + usage.cacheReadTokens + usage.cacheWriteTokens
            let inStr = OrbitContextOccupancyLogic.formatTokenCount(totalInputTokens)
            let outStr = OrbitContextOccupancyLogic.formatTokenCount(usage.outputTokens)
            HStack(spacing: OrbitSpacing.md) {
                usageMetric(label: OrbitL10n.tr("Turns"), value: "\(usage.turns)")
                OrbitHairline(axis: .vertical).frame(height: 26)
                usageMetric(label: OrbitL10n.tr("In / Out"), value: "\(inStr) / \(outStr)")
                OrbitHairline(axis: .vertical).frame(height: 26)
                usageMetric(label: OrbitL10n.tr("Est. Cost"), value: String(format: "$%.3f", usage.estimatedCostUsd))
            }
            .padding(OrbitSpacing.md)
            .frame(maxWidth: .infinity)
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))
        }
    }

    private func usageMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
            Text(value)
                .font(OrbitTypography.code(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func overviewToneColor(_ tone: OrbitBadgeTone) -> Color {
        switch tone {
        case .critical: return palette.danger
        case .accent: return palette.primary
        case .muted: return palette.warning
        case .none: return .clear
        }
    }

    private func metaPill(_ text: String, icon: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(OrbitTypography.iconMicro)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(OrbitTypography.meta(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(palette.fgSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(palette.subtleFill, in: Capsule())
        .accessibilityElement(children: .combine)
    }

    // MARK: - 2. Quick Workspace Actions

    private var quickActionsSection: some View {
        let diff = store.diffTotals
        let terminalCount = store.selectedHostDetail?.terminals.count ?? 0
        let fileCount = store.workspaceFilesList.count
        let btwCount = store.activeSideQuestions.count
        let activeHostId = store.selectedHostId
        let activeAgentId = store.selectedAgentId

        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.tr("Workspace Tools"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                actionRow(
                    title: OrbitL10n.tr("Diff Review"),
                    icon: "arrow.left.arrow.right",
                    badge: diff.fileCount > 0 ? OrbitL10n.fmt("%d files (+%d -%d)", diff.fileCount, diff.additions, diff.deletions) : nil
                ) {
                    onNavigateAction?()
                    store.openGitDiff(hostId: activeHostId)
                }

                OrbitHairline().padding(.leading, 44)

                actionRow(
                    title: OrbitL10n.tr("Files Explorer"),
                    icon: "folder",
                    badge: fileCount > 0 ? "\(fileCount)" : nil
                ) {
                    onNavigateAction?()
                    store.openWorkspaceFiles(hostId: activeHostId)
                }

                OrbitHairline().padding(.leading, 44)

                actionRow(
                    title: OrbitL10n.tr("Terminal"),
                    icon: "terminal",
                    badge: terminalCount > 0 ? OrbitL10n.fmt("%d active", terminalCount) : nil
                ) {
                    onNavigateAction?()
                    store.openTerminal(hostId: activeHostId)
                }

                OrbitHairline().padding(.leading, 44)

                actionRow(
                    title: OrbitL10n.tr("Side Question (/btw)"),
                    icon: "bubble.left.and.bubble.right",
                    badge: btwCount > 0 ? "\(btwCount)" : nil
                ) {
                    onNavigateAction?()
                    store.openSideQuestion()
                }

                if store.activeAgent != nil {
                    OrbitHairline().padding(.leading, 44)

                    actionRow(
                        title: OrbitL10n.tr("Find in Chat"),
                        icon: "magnifyingglass",
                        badge: nil
                    ) {
                        onNavigateAction?()
                        store.isStageFindBarVisible = true
                    }

                    OrbitHairline().padding(.leading, 44)

                    actionRow(
                        title: OrbitL10n.tr("Export Transcript"),
                        icon: "square.and.arrow.up",
                        badge: nil
                    ) {
                        onNavigateAction?()
                        store.presentSheetSafely(.transcriptExport(hostId: activeHostId, agentId: activeAgentId))
                    }
                }

                if let ws = store.activeWorkspace, ws.isCurated || store.activeWorkspacePeers.count > 1 {
                    OrbitHairline().padding(.leading, 44)

                    actionRow(
                        title: OrbitL10n.tr("Mission Board"),
                        icon: "doc.richtext",
                        badge: ws.boardRevision > 0 ? "v\(ws.boardRevision)" : nil
                    ) {
                        onNavigateAction?()
                        store.openWorkspaceBoard(workspaceId: ws.workspaceId, hostId: activeHostId)
                    }
                }
            }
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    private func actionRow(
        title: String,
        icon: String,
        badge: String?,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            store.hapticLight()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)

                Text(title)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)

                Spacer(minLength: 4)

                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }

                Image(systemName: "chevron.right")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, 10)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
    }
}
