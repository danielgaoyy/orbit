import AppKit
import Observation
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Persistent Host State Box (Avoids `NSHostingView.rootView` Resets & Unsubscribes While Hidden)

@MainActor
@Observable
final class OrbitStageOverviewHostState {
    var isVisible: Bool = false
    var isDocked: Bool = true
    var maxHeight: CGFloat = OrbitMacStageOverviewLogic.maxPanelHeight
}

// MARK: - 100% Native macOS Right-Side Stage Overview Panel (Liquid Glass + Tauri Functional Parity)

struct OrbitMacStageOverviewPanel: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hostState: OrbitStageOverviewHostState
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedPagination: Set<String> = []
    @State private var expandedTaskIds: Set<String> = []
    @State private var isStoppingBackground: Bool = false

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        // Short-circuit completely while hidden so SwiftUI unsubscribes from `store`, `stageStore`,
        // `TimelineView`s, and `ProgressView`s with zero 30Hz background work.
        if !hostState.isVisible {
            EmptyView()
        } else {
            Group {
                if store.isActiveSessionPersonalRouter {
                    OrbitMacPersonalAgentBriefingRail(
                        store: store,
                        preferences: preferences,
                        showsAwayBanner: false,
                        isDocked: hostState.isDocked,
                        onClose: onClose,
                        onOpenSettings: { store.onOpenSettingsRequested?(.providers) }
                    )
                    .frame(maxHeight: hostState.maxHeight)
                } else {
                    visibleBody
                }
            }
            .padding(OrbitOverviewHostBleedLayout.cardEdgeInsets)
        }
    }

    @ViewBuilder
    private var visibleBody: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = store.activeScope?.hostId ?? store.fleet.selectedHostId ?? ""
        let agentId = store.activeScope?.agentId ?? ""
        let hostDetail = store.fleet.hostDetailsById[hostId]
        let stageStore = store.activeStageStore
        // Read granular aux properties (NEVER `stageStore.stage`!) so 30Hz streaming text tokens
        // with `auxUnchanged == true` NEVER invalidate or re-render Overview.
        let insights = stageStore?.insights
        let sessionTurnDiffs = stageStore?.sessionTurnDiffs ?? []
        let activeAgent: FfiAgentCard? = {
            if let stageCard = stageStore?.agentCard, stageCard.agentId == agentId {
                return stageCard
            }
            return store.activeAgent
        }()
        let cwd = (activeAgent?.cwd.isEmpty == false ? activeAgent?.cwd : nil) ?? store.activeCwd
        let workspaceId = activeAgent?.workspaceId

        let reviewSummary = OrbitMacStageOverviewLogic.resolveReviewSummary(
            gitReview: store.activeGitReview,
            sessionTurnDiffs: sessionTurnDiffs
        )
        let terminalCount = OrbitMacStageOverviewLogic.scopedTerminalCount(
            hostTerminals: hostDetail?.terminals ?? [],
            cwd: cwd
        )
        let workspace = workspaceId.flatMap { wsId in
            hostDetail?.workspaces.first(where: { $0.workspaceId == wsId })
        }
        let boardRevision: UInt64 = {
            if let wsId = workspaceId, let cached = hostDetail?.workspaceBoards[wsId] {
                return cached.revision
            }
            return workspace?.boardRevision ?? 0
        }()
        let showGroupNotes = (workspaceId != nil)
            && (activeAgent?.parentAgentId == nil)
            && ((workspace?.isCurated == true) || boardRevision > 0)

        let rawBackgroundTasks = insights?.backgroundTasks ?? []
        // Match Tauri ordering: running background tasks first, then settled tasks.
        let backgroundTasks = rawBackgroundTasks.filter { $0.status == .running }
            + rawBackgroundTasks.filter { $0.status != .running }
        let runningBgTaskCount = backgroundTasks.filter { $0.status == .running }.count
        let hasOnlyRunningTimers = OrbitMacStageOverviewLogic.hasOnlyRunningTimerTasks(backgroundTasks)
        let canStopBackground = (activeAgent?.hasBackgroundTasks == true || runningBgTaskCount > 0)
            && !(activeAgent?.isForegroundRunning ?? false)

        let insightsSubagents = insights?.subagents ?? []
        let hasLiveHostSubagents = (hostDetail?.providerSubagents[agentId]?.isEmpty == false)
            || (hostDetail?.agents.contains(where: { $0.parentAgentId == agentId && $0.archivedAtRfc3339 == nil }) == true)
        let hasSubagentCandidates = !insightsSubagents.isEmpty
            || hasLiveHostSubagents
            || activeAgent?.hasRunningSubagents == true
            || activeAgent?.isBackgroundWaiting == true
            || !rawBackgroundTasks.isEmpty
            || store.fleet.totalPendingApprovals > 0
        let subagents: [OrbitOverviewSubagentItem] = {
            guard hasSubagentCandidates else { return [] }
            let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
            return OrbitMacStageOverviewLogic.collectSubagents(
                hostId: hostId,
                parentAgentId: agentId,
                hostDetailsById: store.fleet.hostDetailsById,
                hostsById: hostsById,
                insightsSubagents: insightsSubagents,
                archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
                backgroundTasks: backgroundTasks
            )
        }()
        let subagentAvatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(subagents)
        let activeSubagentCount = subagents.filter { $0.status == .running }.count
        let awaitingSubagentCount = subagents.filter { $0.status == .awaitingPermission }.count
        let settledManagedSubagents = subagents.filter { $0.isSettled && $0.isManaged && $0.childAgentId != nil }
        let settledProviderSubagents = subagents.filter { $0.isSettled && !$0.isManaged }
        let hasArchivableSubagents = !settledManagedSubagents.isEmpty || !settledProviderSubagents.isEmpty

        let activeGoal = OrbitMacStageOverviewLogic.activeGoal(for: agentId, in: hostDetail)
        let armedTimers = OrbitMacStageOverviewLogic.armedTimers(for: agentId, in: hostDetail)
        let hasGoalOrTimers = activeGoal != nil || !armedTimers.isEmpty

        let optimisticPrs: [FfiSessionPullRequest] = {
            var collected: [FfiSessionPullRequest] = []
            if !hostId.isEmpty && !cwd.isEmpty {
                collected.append(contentsOf: store.ui.sessionCreatedPrsByScope["\(hostId)::\(cwd)"] ?? [])
            }
            if !hostId.isEmpty && !agentId.isEmpty {
                collected.append(contentsOf: store.ui.sessionCreatedPrsByScope["\(hostId)::\(agentId)"] ?? [])
            }
            return collected
        }()
        let pullRequests = OrbitMacStageOverviewLogic.mergePullRequests(
            insightsPrs: insights?.pullRequests ?? [],
            sessionCreatedPrs: optimisticPrs
        )
        let artifacts = OrbitMacStageOverviewLogic.collectArtifacts(
            hostArtifacts: hostDetail?.artifacts ?? store.activeArtifacts,
            workspaceId: workspaceId,
            agentId: agentId
        )
        let links = OrbitMacStageOverviewLogic.buildLinks(
            localUrls: insights?.detectedLocalUrls ?? [],
            externalLinks: insights?.detectedLinks ?? []
        )
        let sideQuestionSummary = OrbitOverviewSideQuestionAggregationLogic.collectEntries(
            hostId: hostId,
            agentId: agentId,
            sideQuestionsByThreadKey: store.ui.sideQuestionsByThreadKey,
            streamingByThreadKey: store.ui.sideQuestionStreamingByThreadKey,
            legacyMessages: store.sideQuestionMessages,
            legacyIsStreaming: store.isSideQuestionStreaming
        )
        let sideQuestionEntries = sideQuestionSummary.entries

        let formattedTouchedFiles = OrbitMacStageOverviewLogic.mergeAndFormatTouchedFiles(
            insightsFiles: insights?.touchedFiles ?? [],
            sessionTurnDiffs: sessionTurnDiffs
        )
        let splitFiles = OrbitMacStageOverviewLogic.splitTouchedFiles(formattedTouchedFiles)
        let hasModifiedFiles = !splitFiles.modified.isEmpty
        let activeFileList = hasModifiedFiles ? splitFiles.modified : splitFiles.read

        let firstVisibleSection: OrbitOverviewSectionID? = {
            if !subagents.isEmpty { return .subagents }
            if hasGoalOrTimers { return .goals }
            if !backgroundTasks.isEmpty { return .tasks }
            if !pullRequests.isEmpty { return .pullRequests }
            if !artifacts.isEmpty { return .artifacts }
            if !links.isEmpty { return .links }
            if !sideQuestionEntries.isEmpty { return .sideQuestions }
            if !activeFileList.isEmpty { return .touchedFiles }
            return nil
        }()
        let hasSecondarySections = firstVisibleSection != nil

        let activeSideTab = store.sidePanel.isOpen ? store.sidePanel.activeTab : nil
        let isReviewActive = activeSideTab?.kind == .review
        let isFilesActive = activeSideTab?.kind == .files
        let isTerminalActive = activeSideTab?.kind == .terminal
        let isBoardActive = activeSideTab?.kind == .board

        VStack(spacing: 0) {
            // 1. Fixed Top Header + Workspace Quick Bar
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Overview"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    OrbitOverviewIconButton(
                        symbol: "xmark",
                        tooltip: OrbitL10n.tr("Toggle Overview (⌘⌥O)"),
                        isCircular: true,
                        action: onClose
                    )
                }
                .padding(.leading, 10)
                .padding(.trailing, 2)
                .frame(height: 28)

                VStack(spacing: 2) {
                    OrbitOverviewQuickBarRow(
                        title: OrbitL10n.tr("overview.review", defaultValue: "Review"),
                        symbol: OrbitMacInspectorView.iconName(for: .review),
                        isSelected: isReviewActive,
                        action: {
                            store.toggleOrOpenInspectorTab(.review, title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"))
                        }
                    ) {
                        if reviewSummary.fileCount > 0 {
                            if reviewSummary.additions > 0 || reviewSummary.deletions > 0 {
                                OrbitOverviewDiffStat(
                                    additions: reviewSummary.additions,
                                    deletions: reviewSummary.deletions,
                                    palette: palette
                                )
                            } else {
                                OrbitOverviewCountBadge(count: reviewSummary.fileCount)
                            }
                        }
                    }

                    OrbitOverviewQuickBarRow(
                        title: OrbitL10n.tr("Files"),
                        symbol: "folder",
                        isSelected: isFilesActive,
                        action: {
                            store.toggleOrOpenInspectorTab(.files, title: OrbitL10n.tr("Files"))
                        }
                    ) {
                        EmptyView()
                    }

                    OrbitOverviewQuickBarRow(
                        title: OrbitL10n.tr("Terminal"),
                        symbol: "terminal",
                        isSelected: isTerminalActive,
                        action: {
                            store.toggleOrOpenInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"))
                        }
                    ) {
                        if terminalCount > 0 {
                            OrbitOverviewCountBadge(count: terminalCount)
                        }
                    }

                    if showGroupNotes {
                        OrbitOverviewQuickBarRow(
                            title: OrbitL10n.tr("Group Notes"),
                            symbol: OrbitMacInspectorView.iconName(for: .board),
                            isSelected: isBoardActive,
                            action: {
                                store.toggleOrOpenInspectorTab(
                                    .board,
                                    title: workspace?.title ?? OrbitL10n.tr("Group Notes")
                                )
                            }
                        ) {
                            if boardRevision > 0 {
                                Text("v\(boardRevision)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 9)
            .padding(.bottom, 8)

            // 2. Scrollable Secondary Body (3-tier priority: Live Runtime -> Deliverables -> Secondary Context)
            if hasSecondarySections {
                OrbitMacGlassSeparator(horizontalInset: 12)

                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 2) {
                            // === Tier 1: Live Runtime ===

                            // 1. Subagents (Recursive depth-8 tree + 24 deterministic animal avatars)
                            if !subagents.isEmpty {
                                let defaultCount = max(activeSubagentCount + awaitingSubagentCount, 5)
                                let isExpanded = expandedPagination.contains("subagents")
                                let visibleSubagents = isExpanded ? subagents : Array(subagents.prefix(defaultCount))
                                OrbitOverviewSection(
                                    title: OrbitL10n.tr("Subagents"),
                                    count: subagents.count,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.subagents),
                                    isRunning: activeSubagentCount > 0,
                                    hasAlert: awaitingSubagentCount > 0,
                                    runningTone: .spinner,
                                    showTopDivider: firstVisibleSection != .subagents,
                                    onToggle: { preferences.toggleOverviewSection(.subagents) },
                                    headerActionVisibility: .hover,
                                    hasHoverRevealedAction: hasArchivableSubagents,
                                    headerAction: {
                                        if hasArchivableSubagents {
                                            Button(OrbitL10n.tr("overview.archiveDone", defaultValue: "Archive done")) {
                                                let managedGrouped = Dictionary(grouping: settledManagedSubagents, by: \.hostId)
                                                let providerKeys = settledProviderSubagents.map { item in
                                                    OrbitMacStageOverviewLogic.providerSubagentArchiveKey(
                                                        hostId: hostId,
                                                        parentAgentId: agentId,
                                                        entryId: item.rawEntryId
                                                    )
                                                }
                                                for key in providerKeys {
                                                    store.ui.archivedProviderSubagentKeys.insert(key)
                                                }
                                                if managedGrouped.isEmpty && !providerKeys.isEmpty {
                                                    let msg = providerKeys.count == 1
                                                        ? OrbitL10n.tr("Archived 1 finished subagent")
                                                        : OrbitL10n.fmt("Archived %d finished subagents", providerKeys.count)
                                                    store.showToast(msg)
                                                }
                                                if !managedGrouped.isEmpty {
                                                    Task { @MainActor in
                                                        for (targetHostId, group) in managedGrouped {
                                                            let ids = group.compactMap(\.childAgentId)
                                                            await store.archiveAgents(hostId: targetHostId, agentIds: ids)
                                                        }
                                                    }
                                                }
                                            }
                                            .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(OrbitMacGlassVibrancy.subtlePillFill, in: Capsule())
                                            .orbitPointingHandCursor()
                                        }
                                    }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visibleSubagents) { item in
                                            let managedTargetId: String? = item.childAgentId.flatMap { childId in
                                                guard !childId.isEmpty else { return nil }
                                                return (!item.hostId.isEmpty && item.hostId != hostId)
                                                    ? "\(item.hostId)::\(childId)"
                                                    : childId
                                            }
                                            let providerSubId: String? = {
                                                guard let pid = item.providerSubagentId, !pid.isEmpty else { return nil }
                                                return pid
                                            }()
                                            let providerTargetId: String? = providerSubId.map { pid in
                                                (!item.hostId.isEmpty && item.hostId != hostId)
                                                    ? "\(item.hostId)::\(pid)"
                                                    : pid
                                            }
                                            let isRowSelected: Bool = {
                                                guard activeSideTab?.kind == .subagent else { return false }
                                                if let childId = item.childAgentId, !childId.isEmpty {
                                                    return activeSideTab?.targetId == managedTargetId
                                                        || activeSideTab?.targetId == childId
                                                        || activeSideTab?.targetId == "\(item.hostId)::\(childId)"
                                                }
                                                if let pid = providerSubId {
                                                    return activeSideTab?.providerSubagentId == pid
                                                        || activeSideTab?.targetId == providerTargetId
                                                        || activeSideTab?.targetId == pid
                                                        || activeSideTab?.targetId == item.id
                                                }
                                                return false
                                            }()

                                            OrbitOverviewSubagentRow(
                                                item: item,
                                                avatarAsset: subagentAvatarsById[item.id],
                                                isSelected: isRowSelected,
                                                palette: palette,
                                                onSelect: {
                                                    if let targetId = managedTargetId {
                                                        store.openInspectorTab(
                                                            .subagent,
                                                            title: item.title,
                                                            targetId: targetId,
                                                            parentAgentId: item.parentAgentId ?? agentId,
                                                            explicitHostId: item.hostId.isEmpty ? nil : item.hostId
                                                        )
                                                    } else if let pid = providerSubId, let targetId = providerTargetId {
                                                        store.openInspectorTab(
                                                            .subagent,
                                                            title: item.title,
                                                            targetId: targetId,
                                                            providerSubagentId: pid,
                                                            parentAgentId: item.parentAgentId ?? agentId,
                                                            explicitHostId: item.hostId.isEmpty ? nil : item.hostId
                                                        )
                                                    }
                                                },
                                                onOpenLog: item.logPath.map { logPath in
                                                    {
                                                        store.openInspectorTab(
                                                            .fileViewer,
                                                            title: OrbitPathLogic.basename(logPath),
                                                            targetId: logPath,
                                                            explicitHostId: item.hostId.isEmpty ? nil : item.hostId
                                                        )
                                                    }
                                                }
                                            )
                                        }
                                        if subagents.count > defaultCount {
                                            OrbitOverviewExpandFooter(
                                                hiddenCount: subagents.count - defaultCount,
                                                isExpanded: isExpanded,
                                                onToggle: { togglePagination("subagents") }
                                            )
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.subagents)
                            }

                            // 2. Active Goal & Armed Timers
                            if hasGoalOrTimers {
                                let label: String = {
                                    if activeGoal != nil && !armedTimers.isEmpty {
                                        return OrbitL10n.tr("Goal & Timers")
                                    }
                                    return activeGoal != nil
                                        ? OrbitL10n.tr("Active Goal")
                                        : OrbitL10n.tr("Armed Timers")
                                }()
                                let goalCount = (activeGoal != nil ? 1 : 0) + armedTimers.count
                                let goalIsLive = activeGoal.map { $0.status != .paused } ?? false
                                let goalIsPaused = activeGoal?.status == .paused

                                OrbitOverviewSection(
                                    title: label,
                                    count: goalCount,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.goals),
                                    isRunning: goalIsLive || !armedTimers.isEmpty,
                                    hasAlert: goalIsPaused,
                                    runningTone: goalIsLive ? .emerald : .timer,
                                    showTopDivider: firstVisibleSection != .goals,
                                    onToggle: { preferences.toggleOverviewSection(.goals) }
                                ) {
                                    VStack(spacing: 2) {
                                        if let goal = activeGoal {
                                            OrbitOverviewGoalRow(
                                                goal: goal,
                                                palette: palette,
                                                onEdit: {
                                                    store.ui.editGoalRequest = OrbitMacEditGoalRequest(
                                                        hostId: hostId,
                                                        goal: goal
                                                    )
                                                },
                                                onControl: { action in
                                                    Task { @MainActor in
                                                        await store.controlGoalRun(hostId: hostId, goalId: goal.goalId, action: action)
                                                    }
                                                }
                                            )
                                        }
                                        ForEach(Array(armedTimers.prefix(3)), id: \.timerId) { timer in
                                            OrbitOverviewTimerRow(
                                                timer: timer,
                                                palette: palette,
                                                onFireNow: {
                                                    Task { @MainActor in
                                                        await store.fireConditionalTimerNow(hostId: hostId, timerId: timer.timerId)
                                                    }
                                                },
                                                onCancel: {
                                                    Task { @MainActor in
                                                        await store.cancelConditionalTimer(hostId: hostId, timerId: timer.timerId)
                                                    }
                                                }
                                            )
                                        }
                                        if armedTimers.count > 3 {
                                            Button {
                                                store.openAutomations()
                                            } label: {
                                                HStack(spacing: 4) {
                                                    Text(OrbitL10n.fmtKey("overview.moreTimers", defaultValue: "+%d more timers", armedTimers.count - 3))
                                                        .font(.system(size: 11, weight: .medium))
                                                    Spacer()
                                                    Image(systemName: "arrow.up.right")
                                                        .font(.system(size: 10, weight: .semibold))
                                                }
                                                .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                                                .padding(.horizontal, 8)
                                                .frame(height: 25)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(OrbitMacGlassRowButtonStyle(cornerRadius: 8))
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.goals)
                            }

                            // 3. Background Tasks
                            if !backgroundTasks.isEmpty {
                                let defaultCount = runningBgTaskCount > 0 ? min(max(runningBgTaskCount, 2), 3) : 2
                                let isExpanded = expandedPagination.contains("tasks")
                                let visibleTasks = isExpanded ? backgroundTasks : Array(backgroundTasks.prefix(defaultCount))

                                OrbitOverviewSection(
                                    title: OrbitL10n.tr("Background Tasks"),
                                    count: backgroundTasks.count,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.tasks),
                                    isRunning: runningBgTaskCount > 0,
                                    hasAlert: false,
                                    runningTone: hasOnlyRunningTimers ? .timer : .emerald,
                                    showTopDivider: firstVisibleSection != .tasks,
                                    onToggle: { preferences.toggleOverviewSection(.tasks) },
                                    headerActionVisibility: .always,
                                    headerAction: {
                                        if canStopBackground {
                                            Button {
                                                guard !isStoppingBackground,
                                                      let core = store.session?.core,
                                                      let scope = store.activeScope else { return }
                                                isStoppingBackground = true
                                                Task { @MainActor in
                                                    defer { isStoppingBackground = false }
                                                    await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                                                        core.interruptAgent(hostId: scope.hostId, agentId: scope.agentId)
                                                    }
                                                }
                                            } label: {
                                                HStack(spacing: 3) {
                                                    Image(systemName: "stop.fill")
                                                        .font(.system(size: 8))
                                                    Text(OrbitL10n.tr("Stop Tasks"))
                                                        .font(.system(size: 11, weight: .medium))
                                                }
                                                .foregroundStyle(palette.danger)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(palette.danger.opacity(0.11), in: Capsule())
                                            }
                                            .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                            .orbitPointingHandCursor(!isStoppingBackground)
                                            .disabled(isStoppingBackground)
                                        }
                                    }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visibleTasks, id: \.id) { task in
                                            OrbitOverviewBackgroundTaskRow(
                                                task: task,
                                                isExpanded: expandedTaskIds.contains(task.id),
                                                palette: palette,
                                                onToggleExpand: {
                                                    if expandedTaskIds.contains(task.id) {
                                                        expandedTaskIds.remove(task.id)
                                                    } else {
                                                        expandedTaskIds.insert(task.id)
                                                    }
                                                },
                                                onOpenLog: { logPath in
                                                    store.openInspectorTab(
                                                        .fileViewer,
                                                        title: OrbitPathLogic.basename(logPath),
                                                        targetId: logPath,
                                                        explicitHostId: hostId.isEmpty ? nil : hostId,
                                                        explicitCwd: cwd.isEmpty ? nil : cwd
                                                    )
                                                }
                                            )
                                        }
                                        if backgroundTasks.count > defaultCount {
                                            OrbitOverviewExpandFooter(
                                                hiddenCount: backgroundTasks.count - defaultCount,
                                                isExpanded: isExpanded,
                                                onToggle: { togglePagination("tasks") }
                                            )
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.tasks)
                            }

                            // === Tier 2: Session Deliverables ===

                            // 4. Pull Requests (insights merged with optimistic sessionCreatedPrs)
                            if !pullRequests.isEmpty {
                                let defaultCount = OrbitMacStageOverviewLogic.defaultVisibleListItems
                                let isExpanded = expandedPagination.contains("prs")
                                let visiblePrs = isExpanded ? pullRequests : Array(pullRequests.prefix(defaultCount))

                                OrbitOverviewSection(
                                    title: OrbitL10n.tr("Pull Requests"),
                                    count: pullRequests.count,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.pullRequests),
                                    showTopDivider: firstVisibleSection != .pullRequests,
                                    onToggle: { preferences.toggleOverviewSection(.pullRequests) }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visiblePrs, id: \.url) { pr in
                                            OrbitOverviewPullRequestRow(pr: pr) {
                                                if let url = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(pr.url) {
                                                    NSWorkspace.shared.open(url)
                                                }
                                            }
                                        }
                                        if pullRequests.count > defaultCount {
                                            OrbitOverviewExpandFooter(
                                                hiddenCount: pullRequests.count - defaultCount,
                                                isExpanded: isExpanded,
                                                onToggle: { togglePagination("prs") }
                                            )
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.pullRequests)
                            }

                            // 5. Artifacts
                            if !artifacts.isEmpty {
                                let defaultCount = OrbitMacStageOverviewLogic.defaultVisibleListItems
                                let isExpanded = expandedPagination.contains("artifacts")
                                let visibleArtifacts = isExpanded ? artifacts : Array(artifacts.prefix(defaultCount))

                                OrbitOverviewSection(
                                    title: OrbitL10n.tr("Artifacts"),
                                    count: artifacts.count,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.artifacts),
                                    showTopDivider: firstVisibleSection != .artifacts,
                                    onToggle: { preferences.toggleOverviewSection(.artifacts) }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visibleArtifacts, id: \.artifactId) { artifact in
                                            OrbitOverviewArtifactRow(
                                                artifact: artifact,
                                                isSelected: activeSideTab?.kind == .artifacts
                                                    && activeSideTab?.targetId == artifact.artifactId,
                                                onSelect: {
                                                    store.openInspectorTab(
                                                        .artifacts,
                                                        title: artifact.title,
                                                        targetId: artifact.artifactId
                                                    )
                                                }
                                            )
                                        }
                                        if artifacts.count > defaultCount {
                                            OrbitOverviewExpandFooter(
                                                hiddenCount: artifacts.count - defaultCount,
                                                isExpanded: isExpanded,
                                                onToggle: { togglePagination("artifacts") }
                                            )
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.artifacts)
                            }

                            // 6. Links
                            if !links.isEmpty {
                                let defaultCount = OrbitMacStageOverviewLogic.defaultVisibleListItems
                                let isExpanded = expandedPagination.contains("links")
                                let visibleLinks = isExpanded ? links : Array(links.prefix(defaultCount))

                                OrbitOverviewSection(
                                    title: OrbitL10n.tr("Links"),
                                    count: links.count,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.links),
                                    showTopDivider: firstVisibleSection != .links,
                                    onToggle: { preferences.toggleOverviewSection(.links) }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visibleLinks) { link in
                                            OrbitOverviewLinkRow(
                                                item: link,
                                                isSelected: link.kind == .local
                                                    && activeSideTab?.kind == .browser
                                                    && activeSideTab?.targetId?.lowercased() == link.url.lowercased(),
                                                onOpen: { resolvedTitle in
                                                    store.openOverviewLink(link, resolvedTitle: resolvedTitle)
                                                }
                                            )
                                        }
                                        if links.count > defaultCount {
                                            OrbitOverviewExpandFooter(
                                                hiddenCount: links.count - defaultCount,
                                                isExpanded: isExpanded,
                                                onToggle: { togglePagination("links") }
                                            )
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.links)
                            }

                            // === Tier 3: Secondary Context ===

                            // 7. Side Questions (/btw) — aggregated across all threads for active (hostId, agentId)
                            if !sideQuestionEntries.isEmpty {
                                let defaultCount = OrbitMacStageOverviewLogic.defaultVisibleListItems
                                let isExpanded = expandedPagination.contains("sideQuestions")
                                let visibleQuestions = isExpanded
                                    ? sideQuestionEntries
                                    : Array(sideQuestionEntries.prefix(defaultCount))
                                let activeSideThreadKey: String = {
                                    guard let raw = activeSideTab?.threadKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                                          !raw.isEmpty else {
                                        return "default"
                                    }
                                    return raw
                                }()

                                OrbitOverviewSection(
                                    title: OrbitL10n.tr("Side Questions"),
                                    count: sideQuestionEntries.count,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.sideQuestions),
                                    isRunning: sideQuestionSummary.anyStreaming,
                                    runningTone: .spinner,
                                    showTopDivider: firstVisibleSection != .sideQuestions,
                                    onToggle: { preferences.toggleOverviewSection(.sideQuestions) }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visibleQuestions) { entry in
                                            OrbitOverviewSideQuestionRow(
                                                text: entry.text,
                                                threadLabel: entry.threadLabel,
                                                isStreaming: entry.isStreaming,
                                                isSelected: activeSideTab?.kind == .sideQuestion
                                                    && activeSideThreadKey == entry.threadKey,
                                                onSelect: {
                                                    store.openInspectorTab(
                                                        .sideQuestion,
                                                        title: OrbitL10n.tr("Side Question"),
                                                        threadKey: entry.threadKey
                                                    )
                                                }
                                            )
                                        }
                                        if sideQuestionEntries.count > defaultCount {
                                            OrbitOverviewExpandFooter(
                                                hiddenCount: sideQuestionEntries.count - defaultCount,
                                                isExpanded: isExpanded,
                                                onToggle: { togglePagination("sideQuestions") }
                                            )
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.sideQuestions)
                            }

                            // 8. Modified / Touched Files (aggregate DiffStat header + per-file diff click)
                            if !activeFileList.isEmpty {
                                let defaultCount = OrbitMacStageOverviewLogic.defaultVisibleTouchedFiles
                                let isExpanded = expandedPagination.contains("touchedFiles")
                                let visibleFiles = isExpanded ? activeFileList : Array(activeFileList.prefix(defaultCount))
                                let aggregate = OrbitMacStageOverviewLogic.aggregateTouchedFiles(activeFileList)

                                OrbitOverviewSection(
                                    title: hasModifiedFiles
                                        ? OrbitL10n.tr("Modified Files")
                                        : OrbitL10n.tr("Touched Files"),
                                    count: activeFileList.count,
                                    isCollapsed: preferences.isOverviewSectionCollapsed(.touchedFiles),
                                    showTopDivider: firstVisibleSection != .touchedFiles,
                                    onToggle: { preferences.toggleOverviewSection(.touchedFiles) },
                                    trailingMeta: {
                                        if aggregate.additions > 0 || aggregate.deletions > 0 {
                                            OrbitOverviewDiffStat(
                                                additions: aggregate.additions,
                                                deletions: aggregate.deletions,
                                                palette: palette
                                            )
                                        }
                                    }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visibleFiles) { file in
                                            let isSelected = (activeSideTab?.kind == .review || activeSideTab?.kind == .fileViewer)
                                                && OrbitMacStageOverviewLogic.doesTouchedFileMatchOpenPath(
                                                    filePath: file.path,
                                                    openPath: activeSideTab?.targetId,
                                                    cwd: cwd
                                                )
                                            OrbitOverviewTouchedFileRow(
                                                file: file,
                                                isSelected: isSelected,
                                                palette: palette,
                                                onSelect: {
                                                    if file.isModified {
                                                        store.openInspectorTab(
                                                            .review,
                                                            title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"),
                                                            targetId: file.path
                                                        )
                                                    } else {
                                                        store.openInspectorTab(
                                                            .fileViewer,
                                                            title: file.basename,
                                                            targetId: file.path
                                                        )
                                                    }
                                                }
                                            )
                                        }
                                        if activeFileList.count > defaultCount {
                                            OrbitOverviewExpandFooter(
                                                hiddenCount: activeFileList.count - defaultCount,
                                                isExpanded: isExpanded,
                                                onToggle: { togglePagination("touchedFiles") }
                                            )
                                        }
                                    }
                                }
                                .id(OrbitOverviewSectionID.touchedFiles)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .orbitGlassScrollEdgeEffect(.vertical)
                    .onAppear {
                        handleOpenOverviewSectionRequest(store.ui.openOverviewSectionRequest, scrollProxy: scrollProxy)
                    }
                    .onChange(of: store.ui.openOverviewSectionRequest) { _, nextSection in
                        handleOpenOverviewSectionRequest(nextSection, scrollProxy: scrollProxy)
                    }
                }
            }
        }
        .frame(width: OrbitMacStageOverviewLogic.panelWidth)
        .frame(maxHeight: hostState.maxHeight)
        .fixedSize(horizontal: true, vertical: !hasSecondarySections)
        .modifier(OrbitOverviewSurfaceModifier(isDocked: hostState.isDocked, palette: palette))
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .onChange(of: store.activeScope) { _, _ in
            expandedPagination.removeAll()
            expandedTaskIds.removeAll()
            isStoppingBackground = false
        }
    }

    private func togglePagination(_ key: String) {
        if expandedPagination.contains(key) {
            expandedPagination.remove(key)
        } else {
            expandedPagination.insert(key)
        }
    }

    private func handleOpenOverviewSectionRequest(
        _ requested: OrbitOverviewSectionID?,
        scrollProxy: ScrollViewProxy
    ) {
        guard let section = requested else { return }
        if preferences.isOverviewSectionCollapsed(section) {
            preferences.toggleOverviewSection(section)
        }
        DispatchQueue.main.async {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                scrollProxy.scrollTo(section, anchor: .top)
            }
        }
        store.ui.openOverviewSectionRequest = nil
    }
}

/// Canonical Liquid Glass geometry & unclipped shadow-bleed metrics shared by the Stage Overview
/// host (`OrbitOverviewPanelHostingView`) and both docked/popover Overview + Briefing surfaces.
enum OrbitOverviewSurfaceStyle {
    /// Concentric `18pt` continuous superellipse (`18pt` outer - `8pt` padding = `10pt` inner row radius).
    static let cornerRadius: CGFloat = 18
}

enum OrbitOverviewHostBleedLayout {
    static let top: CGFloat = 12
    static let leading: CGFloat = 14
    static let trailing: CGFloat = 14
    static let bottom: CGFloat = 16

    static var hostWidth: CGFloat {
        OrbitMacStageOverviewLogic.panelWidth + leading + trailing
    }

    static var hostTopConstant: CGFloat {
        12 - top
    }

    static var hostTrailingConstant: CGFloat {
        -(OrbitMacStageOverviewLogic.rightInset - trailing)
    }

    static var cardEdgeInsets: EdgeInsets {
        EdgeInsets(top: top, leading: leading, bottom: bottom, trailing: trailing)
    }

    static func visibleCardRect(inBounds bounds: CGRect, isFlipped: Bool) -> CGRect {
        let width = max(0, bounds.width - leading - trailing)
        let height = max(0, bounds.height - top - bottom)
        let y = isFlipped ? top : bottom
        return CGRect(x: leading, y: y, width: width, height: height)
    }
}

/// Native macOS 26+ Liquid Glass surface for BOTH docked and floating popover Overview / Briefing
/// cards, clipping internal scroll content strictly inside the continuous rounded glass shape while
/// letting the outer Liquid Glass optical rim and ambient drop shadow breathe unclipped.
/// Falls back cleanly to `.regularMaterial` with subtle hairline bevel on macOS 14–15.
struct OrbitOverviewSurfaceModifier: ViewModifier {
    let isDocked: Bool
    var cornerRadius: CGFloat = OrbitOverviewSurfaceStyle.cornerRadius
    let palette: OrbitPalette

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .clipShape(shape)
            .orbitLiquidGlassSurface(cornerRadius: cornerRadius)
    }
}
