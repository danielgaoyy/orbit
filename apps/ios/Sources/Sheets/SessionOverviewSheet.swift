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
    @ObservedObject private var stageState: OrbitStageStreamState
    var onNavigateAction: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedTaskIds: Set<String> = []
    @State private var renameTarget: RenameTarget?
    @State private var isRenamePresented = false
    @State private var renameTitle = ""
    @State private var renameHandle = ""
    @State private var pendingOutlineJump: OutlineItem?
    @State private var outlineError: String?
    @State private var cachedOutlineKey: OutlineCacheKey?
    @State private var cachedOutlineItems: [OutlineItem] = []
    @State private var pendingStopTask: FfiSessionBackgroundTask?
    @State private var isStopTaskConfirmPresented = false

    private struct RenameTarget {
        let hostId: String
        let agentId: String
    }

    private struct ManagedSubagentRow: Identifiable {
        let index: Int
        let hostId: String
        let agent: FfiAgentCard
        var id: String { "\(hostId)::\(agent.agentId)" }
    }

    private struct TouchedFileRow: Identifiable {
        let id: String
        let index: Int
        let file: FfiSessionTouchedFile
    }

    private struct OutlineCacheKey: Equatable {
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

    private struct OutlineItem: Identifiable, Equatable {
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
        self._stageState = ObservedObject(wrappedValue: store.stageState)
        self.onNavigateAction = onNavigateAction
    }

    private var insights: FfiSessionInsights? {
        stageState.agentStage?.insights
    }

    private var isOutlinePartial: Bool {
        stageState.effectiveHasOlderHistory
            || (stageState.agentStage?.insights.outlinePrompts.isEmpty == true && stageState.windowStartTurnIndex > 0)
    }

    private var currentOutlineCacheKey: OutlineCacheKey? {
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

    private func syncOutlineCache(for key: OutlineCacheKey?) {
        guard cachedOutlineKey != key else { return }
        cachedOutlineKey = key
        cachedOutlineItems = computeTurnOutlineItems()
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
        return (insights?.subagents ?? []).filter { entry in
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
        let outlineKey = currentOutlineCacheKey
        let outline = (cachedOutlineKey == outlineKey) ? cachedOutlineItems : computeTurnOutlineItems()
        let managed = managedSubagents
        let native = providerSubagents
        let standaloneInsights = standaloneInsightSubagents(managed: managed, native: native)
        let tasks = insights?.backgroundTasks ?? []
        let files = insights?.touchedFiles ?? []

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
            .onChange(of: store.overviewFocusSection) { focus in
                if let focus {
                    scrollToOverviewSection(focus, using: scrollProxy, hasSubagents: !managed.isEmpty || !native.isEmpty || !standaloneInsights.isEmpty, hasTasks: !tasks.isEmpty)
                }
            }
        }
        .background((palette.isDark ? palette.canvas : palette.drawer).ignoresSafeArea())
        .onAppear {
            syncOutlineCache(for: outlineKey)
            store.refreshActiveSessionUsage()
        }
        .onChange(of: outlineKey) { nextKey in
            syncOutlineCache(for: nextKey)
        }
        .alert(OrbitL10n.tr("Rename Session"), isPresented: $isRenamePresented, presenting: renameTarget) { target in
            TextField(OrbitL10n.tr("Title"), text: $renameTitle)
            TextField(OrbitL10n.tr("Handle"), text: $renameHandle)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(OrbitL10n.tr("Save")) { saveRename(target) }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(OrbitL10n.tr("Enter a new display name or handle."))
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
        .onChange(of: store.hostSelectionEpoch) { _ in resetSessionActions() }
        .onChange(of: store.selectedAgentId) { _ in resetSessionActions() }
    }

    private func resetSessionActions() {
        pendingOutlineJump = nil
        outlineError = nil
        isRenamePresented = false
        renameTarget = nil
        isStopTaskConfirmPresented = false
        pendingStopTask = nil
    }

    private func saveRename(_ target: RenameTarget) {
        guard target.hostId == store.selectedHostId, target.agentId == store.selectedAgentId else { return }
        let title = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = renameHandle.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        guard !title.isEmpty || !handle.isEmpty else { return }
        store.updateAgentIdentity(
            hostId: target.hostId,
            agentId: target.agentId,
            handle: handle.isEmpty ? nil : handle,
            title: title.isEmpty ? nil : title,
            lockHandle: !handle.isEmpty,
            lockTitle: !title.isEmpty
        )
    }

    private func jumpToOutlineItem(_ item: OutlineItem) async {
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

    private func subagentsSection(
        managed: [(hostId: String, agent: FfiAgentCard)],
        native: [FfiProviderSubagentDescriptor],
        standaloneInsights: [FfiSessionSubagentEntry]
    ) -> some View {
        let managedRows = managed.enumerated().map { idx, entry in
            ManagedSubagentRow(index: idx, hostId: entry.hostId, agent: entry.agent)
        }
        let total = managed.count + native.count + standaloneInsights.count
        let parentHost = store.selectedHostId ?? ""
        let parentAgent = store.selectedAgentId ?? ""
        let parentInFlight = store.activeAgent?.isSessionInFlight ?? false
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack {
                Text(OrbitL10n.fmt("Subagents (%d)", total))
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: OrbitSpacing.sm)
                Button {
                    store.hapticLight()
                    onNavigateAction?()
                    store.presentSheetSafely(.subagentsList)
                } label: {
                    Text(OrbitL10n.tr("Manage"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Manage subagents"))
            }
            .padding(.horizontal, 4)

            LazyVStack(spacing: 0) {
                ForEach(managedRows) { row in
                    let child = row.agent
                    let isArchived = child.archivedAtRfc3339 != nil
                    let lowerLabel = child.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let isFailed = lowerLabel.contains("error") || lowerLabel.contains("fail")
                    let isStopped = lowerLabel == "closed" || lowerLabel.contains("stopped") || lowerLabel.contains("cancel")
                    let dotColor: Color? = !isArchived && child.isAwaitingPermission
                        ? palette.warning
                        : (!isArchived && child.isRunning ? palette.direct : (isFailed ? palette.danger : nil))
                    let displayTitle = child.title.isEmpty ? child.providerLabel : child.title
                    let statusText: String = {
                        if isFailed { return OrbitL10n.tr("Failed") }
                        if isStopped { return OrbitL10n.tr("Canceled") }
                        if isArchived { return OrbitL10n.tr("Completed") }
                        return OrbitFormatters.localizedStatusLabel(child.statusLabel)
                    }()
                    Button {
                        store.hapticLight()
                        store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                            hostId: row.hostId,
                            parentHostId: child.parentHostId ?? parentHost,
                            parentAgentId: child.parentAgentId ?? parentAgent,
                            childAgentId: child.agentId,
                            providerSubagentId: nil,
                            title: displayTitle,
                            fallbackPrompt: child.taskSummary
                        )
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            CachedSubagentAvatarView(
                                seed: child.agentId,
                                size: 22,
                                statusDotColor: dotColor
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(displayTitle)
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(statusText)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(!isArchived && child.isAwaitingPermission ? palette.warning : palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 8)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)

                    if row.index < managedRows.count - 1 || !native.isEmpty || !standaloneInsights.isEmpty {
                        OrbitHairline().padding(.leading, 44)
                    }
                }

                ForEach(Array(native.enumerated()), id: \.element.subagentId) { idx, desc in
                    let isRunning = desc.status == .running && parentInFlight
                    let dotColor: Color? = isRunning
                        ? palette.direct
                        : (desc.status == .failed ? palette.danger : nil)
                    let displayTitle = desc.title.isEmpty ? desc.subagentId : desc.title
                    let statusLabel: String = {
                        switch desc.status {
                        case .running: return isRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Completed")
                        case .completed: return OrbitL10n.tr("Completed")
                        case .failed: return OrbitL10n.tr("Failed")
                        case .canceled: return OrbitL10n.tr("Canceled")
                        }
                    }()
                    Button {
                        store.hapticLight()
                        store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                            hostId: parentHost,
                            parentHostId: parentHost,
                            parentAgentId: desc.parentAgentId.isEmpty ? parentAgent : desc.parentAgentId,
                            childAgentId: nil,
                            providerSubagentId: desc.subagentId,
                            title: displayTitle,
                            fallbackPrompt: OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(desc.subtitle)
                        )
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            CachedSubagentAvatarView(
                                seed: desc.subagentId,
                                size: 22,
                                statusDotColor: dotColor
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(displayTitle)
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(statusLabel)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(desc.status == .failed ? palette.danger : palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 8)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)

                    if idx < native.count - 1 || !standaloneInsights.isEmpty {
                        OrbitHairline().padding(.leading, 44)
                    }
                }

                ForEach(Array(standaloneInsights.enumerated()), id: \.element.id) { idx, entry in
                    let isRunning = entry.status == .running && parentInFlight
                    let dotColor: Color? = isRunning
                        ? palette.direct
                        : (entry.status == .failed ? palette.danger : nil)
                    let displayTitle = entry.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? OrbitL10n.tr("Subagent")
                        : entry.role
                    let statusLabel: String = {
                        switch entry.status {
                        case .running: return isRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Completed")
                        case .completed: return OrbitL10n.tr("Completed")
                        case .failed: return OrbitL10n.tr("Failed")
                        case .denied: return OrbitL10n.tr("Canceled")
                        }
                    }()
                    HStack(spacing: OrbitSpacing.sm) {
                        CachedSubagentAvatarView(
                            seed: entry.avatarSlug ?? entry.id,
                            size: 22,
                            statusDotColor: dotColor
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(displayTitle)
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text(statusLabel)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(entry.status == .failed ? palette.danger : palette.fgMuted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, 8)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)

                    if idx < standaloneInsights.count - 1 {
                        OrbitHairline().padding(.leading, 44)
                    }
                }
            }
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))
        }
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

    // MARK: - 1. Session Summary + AI Sparkle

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
                        renameTarget = RenameTarget(hostId: hid, agentId: agent.agentId)
                        renameTitle = agent.title
                        renameHandle = agent.handle ?? ""
                        isRenamePresented = true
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

    private func overviewToneColor(_ tone: OrbitBadgeTone) -> Color {
        switch tone {
        case .critical: return palette.danger
        case .accent: return palette.primary
        case .muted: return palette.warning
        case .none: return .clear
        }
    }

    private func turnOutlineSection(_ items: [OutlineItem]) -> some View {
        let partial = isOutlinePartial
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.tr("Turn Outline"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            if partial {
                Text(OrbitL10n.tr("Showing loaded history"))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 4)
                    .accessibilityHint(OrbitL10n.tr("Load older messages in the stage to view earlier prompts."))
            }

            if let outlineError {
                Text(outlineError)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 4)
            }

            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    Button {
                        store.hapticLight()
                        outlineError = nil
                        pendingOutlineJump = item
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(partial ? "…" : "#\(item.index)")
                                .font(OrbitTypography.code(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(palette.primary)
                                .frame(minWidth: 26, alignment: .leading)

                            Text(item.preview)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            Spacer(minLength: OrbitSpacing.xs)

                            if pendingOutlineJump == item {
                                OrbitSpinnerRingView(color: palette.fgSecondary, size: 12)
                            } else {
                                Image(systemName: "arrow.up.forward")
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        partial
                            ? OrbitL10n.fmt("Loaded turn: %@", item.preview)
                            : OrbitL10n.fmt("Turn %d: %@", item.index, item.preview)
                    )

                    if item.id != items.last?.id {
                        OrbitHairline().padding(.leading, OrbitSpacing.md)
                    }
                }
            }
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))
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
        let terminalCount = store.currentHostDetail?.terminals.count ?? 0
        let fileCount = store.workspaceFilesList.count
        let btwCount = store.activeSideQuestions.count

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
                    store.openGitDiff()
                }

                OrbitHairline().padding(.leading, 44)

                actionRow(
                    title: OrbitL10n.tr("Files Explorer"),
                    icon: "folder",
                    badge: fileCount > 0 ? "\(fileCount)" : nil
                ) {
                    onNavigateAction?()
                    store.openWorkspaceFiles()
                }

                OrbitHairline().padding(.leading, 44)

                actionRow(
                    title: OrbitL10n.tr("Terminal"),
                    icon: "terminal",
                    badge: terminalCount > 0 ? OrbitL10n.fmt("%d active", terminalCount) : nil
                ) {
                    onNavigateAction?()
                    store.openTerminal()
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
                        store.presentSheetSafely(.transcriptExport)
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
                        store.openWorkspaceBoard(workspaceId: ws.workspaceId, hostId: store.selectedHostId)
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

    // MARK: - 3. Live Background Tasks

    private func backgroundTasksSection(_ tasks: [FfiSessionBackgroundTask]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.fmt("Background Tasks (%d)", tasks.count))
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            LazyVStack(spacing: OrbitSpacing.sm) {
                ForEach(tasks, id: \.id) { task in
                    backgroundTaskCard(task)
                }
            }
        }
    }

    private func backgroundTaskCard(_ task: FfiSessionBackgroundTask) -> some View {
        let isExpanded = expandedTaskIds.contains(task.id)
        let isRunning = task.status == .running
        let hasLogPath = !(task.logPath?.isEmpty ?? true)

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                if isRunning {
                    PulsingDotView(color: palette.direct, size: 7)
                } else {
                    Circle()
                        .fill(palette.fgMuted)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if !task.subtitle.isEmpty {
                            Text(task.subtitle)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        if isRunning, let startMs = task.startedAtMs {
                            OverviewElapsedTickerView(startedAtMs: startMs, color: palette.direct)
                        }
                    }
                }
                .accessibilityElement(children: .combine)

                Spacer(minLength: 4)

                Button {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        if isExpanded {
                            expandedTaskIds.remove(task.id)
                        } else {
                            expandedTaskIds.insert(task.id)
                        }
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .background(palette.subtleFill, in: Circle())
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    isExpanded
                        ? OrbitL10n.tr("Collapse task details")
                        : OrbitL10n.tr("Expand task details")
                )
                .accessibilityValue(
                    isExpanded
                        ? OrbitL10n.tr("Expanded")
                        : OrbitL10n.tr("Collapsed")
                )
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    if let cmd = task.command, !cmd.isEmpty {
                        Text("$ \(cmd)")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.code)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    if let preview = task.outputPreview, !preview.isEmpty {
                        Text(preview)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(8)
                    }
                }
                .transition(.orbitDisclosure(reduceMotion: reduceMotion))
            }

            if hasLogPath || isRunning {
                HStack(spacing: OrbitSpacing.md) {
                    if let logPath = task.logPath, !logPath.isEmpty {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            onNavigateAction?()
                            store.openWorkspaceFiles(initialPath: logPath)
                        } label: {
                            Label(OrbitL10n.tr("Open Log"), systemImage: "doc.text")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.vertical, 10)
                                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 0)

                    if isRunning {
                        Button {
                            OrbitHaptics.trigger(.warning)
                            pendingStopTask = task
                            isStopTaskConfirmPresented = true
                        } label: {
                            Label(OrbitL10n.tr("Stop Task"), systemImage: "stop.circle")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.danger)
                                .padding(.vertical, 10)
                                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isRunning ? palette.direct.opacity(0.32) : palette.hairline, lineWidth: 0.5)
        )
    }

    // MARK: - 4. Touched Files Section

    private func deduplicatedTouchedFileRows(_ files: [FfiSessionTouchedFile]) -> [TouchedFileRow] {
        var counts: [String: Int] = [:]
        return files.prefix(20).enumerated().map { idx, tf in
            let base = tf.path.isEmpty ? tf.displayPath : tf.path
            let seen = counts[base, default: 0]
            counts[base] = seen + 1
            let id = seen == 0 ? base : "\(base)#\(seen)"
            return TouchedFileRow(id: id, index: idx, file: tf)
        }
    }

    private func touchedFilesSection(_ files: [FfiSessionTouchedFile]) -> some View {
        let rows = deduplicatedTouchedFileRows(files)
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.fmt("Touched Files (%d)", files.count))
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    let tf = row.file
                    if row.index > 0 { OrbitHairline().padding(.leading, 40) }
                    Button {
                        OrbitHaptics.trigger(.selection)
                        onNavigateAction?()
                        if tf.action == .edited || tf.action == .created {
                            store.openGitDiff(focusFilePath: tf.path)
                        } else {
                            let target = tf.path.isEmpty ? tf.displayPath : tf.path
                            store.openWorkspaceFiles(initialPath: target)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: OrbitFormatters.semanticFileIcon(for: OrbitFormatters.shortPath(tf.displayPath)))
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18)
                                .accessibilityHidden(true)

                            Text(tf.displayPath)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 4)

                            if tf.additions > 0 || tf.deletions > 0 {
                                HStack(spacing: 4) {
                                    if tf.additions > 0 {
                                        Text("+\(tf.additions)")
                                            .font(OrbitTypography.code(.regular))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.added)
                                    }
                                    if tf.deletions > 0 {
                                        Text("-\(tf.deletions)")
                                            .font(OrbitTypography.code(.regular))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.removed)
                                    }
                                }
                            } else {
                                Text(actionLabel(tf.action))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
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
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    private func actionLabel(_ action: FfiSessionTouchedFileAction) -> String {
        switch action {
        case .created: return OrbitL10n.tr("New")
        case .edited: return OrbitL10n.tr("Edited")
        case .read: return OrbitL10n.tr("Read")
        }
    }
}

/// Isolated elapsed ticker that pauses when the app leaves the foreground.
private struct OverviewElapsedTickerView: View {
    let startedAtMs: Int64
    let color: Color

    @Environment(\.scenePhase) private var scenePhase

    private func formatted(at date: Date) -> String {
        let sec = max(0, Int(date.timeIntervalSince1970) - Int(startedAtMs / 1000))
        return String(format: "%d:%02d", sec / 60, sec % 60)
    }

    var body: some View {
        if scenePhase == .active {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(formatted(at: ctx.date))
                    .font(OrbitTypography.code(.regular))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
        } else {
            Text(formatted(at: Date()))
                .font(OrbitTypography.code(.regular))
                .monospacedDigit()
                .foregroundStyle(color)
        }
    }
}
