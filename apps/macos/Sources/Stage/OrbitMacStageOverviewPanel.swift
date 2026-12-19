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
        // Short-circuit completely while hidden so SwiftUI unsubscribes from `store`, `stageStore`,
        // `TimelineView`s, and `ProgressView`s with zero 30Hz background work.
        if !hostState.isVisible {
            EmptyView()
        } else if store.isActiveSessionPersonalRouter {
            OrbitMacPersonalAgentBriefingRail(
                store: store,
                preferences: preferences,
                onClose: onClose,
                onOpenSettings: { store.onOpenSettingsRequested?(.providers) }
            )
            .frame(maxHeight: hostState.maxHeight)
        } else {
            visibleBody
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
        let activeAgent = store.activeAgent
        let cwd = store.activeCwd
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

        let backgroundTasks = insights?.backgroundTasks ?? []
        let runningBgTaskCount = backgroundTasks.filter { $0.status == .running }.count
        let hasOnlyRunningTimers = OrbitMacStageOverviewLogic.hasOnlyRunningTimerTasks(backgroundTasks)
        let canStopBackground = (activeAgent?.hasBackgroundTasks == true || runningBgTaskCount > 0)
            && !(activeAgent?.isForegroundRunning ?? false)

        let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
        let subagents = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: hostId,
            parentAgentId: agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: insights?.subagents ?? [],
            archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
            backgroundTasks: backgroundTasks
        )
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

        let hasSecondarySections = !subagents.isEmpty
            || hasGoalOrTimers
            || !backgroundTasks.isEmpty
            || !pullRequests.isEmpty
            || !artifacts.isEmpty
            || !links.isEmpty
            || !sideQuestionEntries.isEmpty
            || !activeFileList.isEmpty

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
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    OrbitOverviewIconButton(
                        symbol: "xmark",
                        tooltip: OrbitL10n.tr("Toggle Overview (⌘⌥O)"),
                        action: onClose
                    )
                }
                .padding(.leading, 8)
                .padding(.trailing, 2)
                .frame(height: 26)

                VStack(spacing: 2) {
                    OrbitOverviewQuickBarRow(
                        title: OrbitL10n.tr("Review"),
                        symbol: "arrow.left.arrow.right",
                        isSelected: isReviewActive,
                        action: {
                            store.toggleOrOpenInspectorTab(.review, title: OrbitL10n.tr("Review"))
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
                            symbol: "doc.text",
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
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 7)

            // 2. Scrollable Secondary Body (3-tier priority: Live Runtime -> Deliverables -> Secondary Context)
            if hasSecondarySections {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.65))
                    .frame(height: 0.5)

                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 4) {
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
                                    onToggle: { preferences.toggleOverviewSection(.subagents) },
                                    headerActionAlwaysVisible: false,
                                    headerAction: {
                                        if hasArchivableSubagents {
                                            Button(OrbitL10n.tr("Archive Finished")) {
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
                                            .buttonStyle(.plain)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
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
                                                    Text(OrbitL10n.fmt("More timers (%d)", armedTimers.count - 3))
                                                        .font(.system(size: 11, weight: .medium))
                                                    Spacer()
                                                    Image(systemName: "arrow.up.right")
                                                        .font(.system(size: 9.5, weight: .semibold))
                                                }
                                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                                .padding(.horizontal, 8)
                                                .frame(height: 24)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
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
                                    onToggle: { preferences.toggleOverviewSection(.tasks) },
                                    headerActionAlwaysVisible: true,
                                    headerAction: {
                                        if canStopBackground {
                                            Button {
                                                guard !isStoppingBackground else { return }
                                                isStoppingBackground = true
                                                store.stopActiveAgent()
                                                Task { @MainActor in
                                                    try? await Task.sleep(nanoseconds: 600_000_000)
                                                    isStoppingBackground = false
                                                }
                                            } label: {
                                                HStack(spacing: 3) {
                                                    Image(systemName: "stop.fill")
                                                        .font(.system(size: 7.5))
                                                    Text(OrbitL10n.tr("Stop Tasks"))
                                                        .font(.system(size: 11, weight: .medium))
                                                }
                                                .foregroundStyle(palette.danger)
                                            }
                                            .buttonStyle(.plain)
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
                                                        targetId: logPath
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
                                    onToggle: { preferences.toggleOverviewSection(.links) }
                                ) {
                                    VStack(spacing: 2) {
                                        ForEach(visibleLinks) { link in
                                            OrbitOverviewLinkRow(
                                                item: link,
                                                isSelected: link.kind == .local
                                                    && activeSideTab?.kind == .browser
                                                    && activeSideTab?.targetId?.lowercased() == link.url.lowercased(),
                                                onOpen: { store.openOverviewLink(link) }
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
                                    onToggle: { preferences.toggleOverviewSection(.touchedFiles) },
                                    headerActionAlwaysVisible: aggregate.additions > 0 || aggregate.deletions > 0,
                                    headerAction: {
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
                                        if aggregate.additions > 0 || aggregate.deletions > 0 {
                                            HStack(spacing: 5) {
                                                OrbitOverviewDiffStat(
                                                    additions: aggregate.additions,
                                                    deletions: aggregate.deletions,
                                                    palette: palette
                                                )
                                                Text(
                                                    aggregate.fileCount == 1
                                                        ? OrbitL10n.tr("across 1 file")
                                                        : OrbitL10n.fmt("across %d files", aggregate.fileCount)
                                                )
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                                Spacer(minLength: 4)
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                        }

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
                                                            title: OrbitL10n.tr("Review"),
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
                        .padding(.vertical, 6)
                    }
                    .scrollBounceBehavior(.basedOnSize)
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

/// Docked Overview uses a crisp opaque elevated surface (zero 120Hz live backdrop-blur resampling
/// over solid canvas); narrow floating popover mode uses native Liquid Glass.
private struct OrbitOverviewSurfaceModifier: ViewModifier {
    let isDocked: Bool
    let palette: OrbitPalette

    @ViewBuilder
    func body(content: Content) -> some View {
        if isDocked {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            content
                .clipShape(shape)
                .background(
                    shape
                        .fill(palette.elevated)
                        .shadow(color: Color.black.opacity(palette.isDark ? 0.22 : 0.08), radius: 10, x: 0, y: 4)
                )
                .overlay(
                    shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                )
        } else {
            content.orbitLiquidGlassSurface(cornerRadius: 16)
        }
    }
}

// MARK: - Reusable Native macOS Overview Primitives

private struct OrbitOverviewIconButton: View {
    let symbol: String
    let tooltip: String
    var tint: Color = Color(nsColor: .secondaryLabelColor)
    var isDisabled: Bool = false
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isHovered ? Color(nsColor: .labelColor) : tint)
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

private struct OrbitOverviewQuickBarRow<Trailing: View>: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isSelected ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                    .frame(width: 16, height: 16)

                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                Spacer(minLength: 6)

                trailing()
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var rowBackground: Color {
        if isSelected {
            return Color(nsColor: .selectedContentBackgroundColor).opacity(0.18)
        }
        if isHovered {
            return Color(nsColor: .quaternarySystemFill)
        }
        return Color.clear
    }
}

private struct OrbitOverviewCountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .padding(.horizontal, 6)
            .frame(height: 17)
            .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
    }
}

private struct OrbitOverviewDiffStat: View {
    let additions: Int
    let deletions: Int
    let palette: OrbitPalette

    var body: some View {
        HStack(spacing: 4) {
            if additions > 0 {
                Text("+\(additions)")
                    .foregroundStyle(palette.added)
            }
            if deletions > 0 {
                Text("-\(deletions)")
                    .foregroundStyle(palette.removed)
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .monospacedDigit()
    }
}

private enum OrbitOverviewSectionRunningTone {
    case spinner
    case emerald
    case timer
}

private struct OrbitOverviewSection<HeaderAction: View, Content: View>: View {
    let title: String
    let count: Int
    let isCollapsed: Bool
    var isRunning: Bool = false
    var hasAlert: Bool = false
    var runningTone: OrbitOverviewSectionRunningTone = .spinner
    let onToggle: () -> Void
    var headerActionAlwaysVisible: Bool = false
    @ViewBuilder var headerAction: () -> HeaderAction
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeaderHovered: Bool = false

    init(
        title: String,
        count: Int,
        isCollapsed: Bool,
        isRunning: Bool = false,
        hasAlert: Bool = false,
        runningTone: OrbitOverviewSectionRunningTone = .spinner,
        onToggle: @escaping () -> Void,
        headerActionAlwaysVisible: Bool = false,
        @ViewBuilder headerAction: @escaping () -> HeaderAction = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.count = count
        self.isCollapsed = isCollapsed
        self.isRunning = isRunning
        self.hasAlert = hasAlert
        self.runningTone = runningTone
        self.onToggle = onToggle
        self.headerActionAlwaysVisible = headerActionAlwaysVisible
        self.headerAction = headerAction
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button(action: onToggle) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isCollapsed)
                            .frame(width: 12, height: 12)

                        Text(title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .lineLimit(1)

                        if isCollapsed && (hasAlert || isRunning) {
                            collapsedStatusIndicator
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if headerActionAlwaysVisible || isHeaderHovered {
                    headerAction()
                }

                if !headerActionAlwaysVisible || !isHeaderHovered {
                    Text("\(count)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        .padding(.trailing, 2)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 24)
            .background(
                isHeaderHovered ? Color(nsColor: .quaternarySystemFill).opacity(0.6) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .onHover { isHeaderHovered = $0 }

            OrbitMacCollapsibleRegion(isExpanded: !isCollapsed) {
                content()
                    .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private var collapsedStatusIndicator: some View {
        if hasAlert {
            Circle()
                .fill(Color.orange)
                .frame(width: 6, height: 6)
        } else {
            switch runningTone {
            case .emerald:
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
            case .timer:
                Image(systemName: "alarm")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            case .spinner:
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.65)
                    .frame(width: 11, height: 11)
            }
        }
    }
}

private struct OrbitOverviewExpandFooter: View {
    let hiddenCount: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onToggle) {
            HStack {
                Text(
                    isExpanded
                        ? OrbitL10n.tr("Show less")
                        : OrbitL10n.fmt("Show %d more", hiddenCount)
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Tier 1 Rows (Subagents, Goals, Timers, Background Tasks)

private struct OrbitOverviewSubagentRow: View {
    let item: OrbitOverviewSubagentItem
    let avatarAsset: OrbitSubagentAvatarAsset?
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void
    var onOpenLog: (() -> Void)? = nil

    @State private var isHovered: Bool = false

    private var isClickable: Bool {
        if item.isManaged, let childId = item.childAgentId, !childId.isEmpty {
            return true
        }
        if let providerSub = item.providerSubagentId, !providerSub.isEmpty {
            return true
        }
        return false
    }

    private var indentLevel: Int {
        min(max(0, item.depth - 1), 5)
    }

    private var lineageTooltip: String {
        if item.lineage.count > 1 {
            return item.lineage.map(\.title).joined(separator: " → ")
        }
        return item.role.isEmpty ? item.title : "\(item.title) — \(item.role)"
    }

    var body: some View {
        HStack(spacing: 0) {
            if indentLevel > 0 {
                HStack(spacing: 0) {
                    Spacer(minLength: CGFloat(indentLevel - 1) * 12 + 5)
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.65))
                        .frame(width: 1)
                        .padding(.vertical, 3)
                    Spacer(minLength: 6)
                }
                .frame(width: CGFloat(indentLevel) * 12)
            }

            Button(action: onSelect) {
                HStack(alignment: .center, spacing: 8) {
                    let avatarSize: CGFloat = indentLevel > 0 ? 20 : 24
                    OrbitSubagentAvatarView(
                        seed: item.avatarSeed,
                        size: avatarSize,
                        assetOverride: avatarAsset,
                        status: item.avatarStatus,
                        showStatusBadge: !item.isActive
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            if let provider = item.provider {
                                OrbitProviderIcon(provider: provider, size: 11)
                            }
                            if let model = item.model, !model.isEmpty {
                                Text(model)
                                    .lineLimit(1)
                            }
                            if let hostName = item.hostName, !hostName.isEmpty {
                                Text("· \(hostName)")
                                    .lineLimit(1)
                            }
                            Text("· \(statusLabel)")
                                .foregroundStyle(statusTextColor)
                                .lineLimit(1)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(rowFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isClickable)
        }
        .overlay(alignment: .trailing) {
            if isHovered, let onOpenLog {
                OrbitOverviewIconButton(
                    symbol: "doc.plaintext",
                    tooltip: OrbitL10n.tr("Open Log"),
                    action: onOpenLog
                )
                .padding(2)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                )
                .padding(.trailing, 4)
            }
        }
        .onHover { isHovered = $0 }
        .help(lineageTooltip)
    }

    private var statusLabel: String {
        switch item.status {
        case .running: return OrbitL10n.tr("Running")
        case .awaitingPermission: return OrbitL10n.tr("Approval Required")
        case .failed: return OrbitL10n.tr("Failed")
        case .denied: return OrbitL10n.tr("Denied")
        case .completed, .idle: return OrbitL10n.tr("Done")
        }
    }

    private var statusTextColor: Color {
        switch item.status {
        case .awaitingPermission: return palette.warning
        case .failed, .denied: return palette.danger
        default: return Color(nsColor: .secondaryLabelColor)
        }
    }

    private var rowFill: Color {
        if isSelected { return Color(nsColor: .selectedContentBackgroundColor).opacity(0.18) }
        if isHovered && isClickable { return Color(nsColor: .quaternarySystemFill) }
        return Color.clear
    }
}

private struct OrbitOverviewGoalRow: View {
    let goal: FfiGoalRunRecord
    let palette: OrbitPalette
    let onEdit: () -> Void
    let onControl: (FfiGoalControlAction) -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let isPaused = goal.status == .paused
        let isVerifying = goal.status == .verifying
        let isLive = goal.status == .running || isVerifying
        let passedCount = goal.criteria.filter(\.passed).count
        let totalCount = goal.criteria.count
        let pauseReason = goal.pauseReason?.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(isVerifying ? palette.accentSky : (isPaused ? palette.warning : palette.direct))
                    .frame(width: 7, height: 7)
                    .padding(.top, 5)

                VStack(alignment: .leading, spacing: 2) {
                    Text(goal.objective)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(2)

                    HStack(spacing: 5) {
                        Image(systemName: "target")
                            .font(.system(size: 10))
                        Text(
                            isVerifying
                                ? OrbitL10n.tr("Verifying")
                                : (isPaused ? OrbitL10n.tr("Paused") : OrbitL10n.tr("Running"))
                        )
                        if totalCount > 0 {
                            Text("· \(passedCount)/\(totalCount)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                        }
                        if goal.maxIterations > 0 {
                            Text("· \(goal.currentIteration)/\(goal.maxIterations)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                        }
                        if isLive {
                            if OrbitMacAppVisibilityState.shared.isVisible {
                                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                                    let elapsedSecs = OrbitMacStageOverviewLogic.computeGoalElapsedSeconds(goal: goal, nowMs: nowMs)
                                    if elapsedSecs > 0 {
                                        Text("· \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: elapsedSecs))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                    }
                                }
                            } else {
                                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                                let elapsedSecs = OrbitMacStageOverviewLogic.computeGoalElapsedSeconds(goal: goal, nowMs: nowMs)
                                if elapsedSecs > 0 {
                                    Text("· \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: elapsedSecs))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                }
                            }
                        } else if goal.activeDurationSecs > 0 {
                            Text("· \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: goal.activeDurationSecs))")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }

                Spacer(minLength: 4)
            }

            if isPaused, let pauseReason, !pauseReason.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.warning)
                        .padding(.top, 1.5)
                    Text(pauseReason)
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .labelColor).opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(3)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5)
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(alignment: .topTrailing) {
            if isHovered {
                HStack(spacing: 2) {
                    OrbitOverviewIconButton(
                        symbol: "pencil",
                        tooltip: OrbitL10n.tr("Edit Goal"),
                        action: onEdit
                    )
                    if let verifyCmd = goal.verifyCommand, !verifyCmd.isEmpty {
                        OrbitOverviewIconButton(
                            symbol: "checkmark.circle",
                            tooltip: "\(OrbitL10n.tr("Verify")): \(verifyCmd)"
                        ) {
                            onControl(.verifyNow)
                        }
                    }
                    OrbitOverviewIconButton(
                        symbol: isPaused ? "play.fill" : "pause.fill",
                        tooltip: isPaused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause")
                    ) {
                        onControl(isPaused ? .resume : .pause)
                    }
                    OrbitOverviewIconButton(
                        symbol: "stop.fill",
                        tooltip: OrbitL10n.tr("Stop"),
                        tint: palette.danger
                    ) {
                        onControl(.cancel)
                    }
                }
                .padding(3)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                )
                .padding(.top, 3)
                .padding(.trailing, 4)
            }
        }
        .onHover { isHovered = $0 }
    }
}

private struct OrbitOverviewTimerRow: View {
    let timer: FfiConditionalTimerRecord
    let palette: OrbitPalette
    let onFireNow: () -> Void
    let onCancel: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "alarm")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .frame(width: 14, height: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if OrbitMacAppVisibilityState.shared.isVisible {
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                            let countdown = OrbitMacStageOverviewLogic.formatTimerCountdown(fireAtMs: timer.fireAtMs, nowMs: nowMs)
                            Text(countdown)
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Color(nsColor: .labelColor))
                        }
                    } else {
                        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                        let countdown = OrbitMacStageOverviewLogic.formatTimerCountdown(fireAtMs: timer.fireAtMs, nowMs: nowMs)
                        Text(countdown)
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Color(nsColor: .labelColor))
                    }
                    if !timer.conditionLabel.isEmpty {
                        Text(timer.conditionLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .lineLimit(1)
                    }
                }

                if !timer.prompt.isEmpty {
                    Text(timer.prompt)
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(alignment: .trailing) {
            if isHovered {
                HStack(spacing: 2) {
                    OrbitOverviewIconButton(
                        symbol: "play.fill",
                        tooltip: OrbitL10n.tr("Fire Now"),
                        action: onFireNow
                    )
                    OrbitOverviewIconButton(
                        symbol: "xmark",
                        tooltip: OrbitL10n.tr("Cancel Timer"),
                        tint: palette.danger,
                        action: onCancel
                    )
                }
                .padding(3)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                )
                .padding(.trailing, 4)
            }
        }
        .onHover { isHovered = $0 }
    }
}

private struct OrbitOverviewBackgroundTaskRow: View {
    let task: FfiSessionBackgroundTask
    let isExpanded: Bool
    let palette: OrbitPalette
    let onToggleExpand: () -> Void
    let onOpenLog: (String) -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let isRunning = task.status == .running
        let isTimerTask = OrbitMacStageOverviewLogic.isTimerBackgroundTask(task)
        let cleanedPreview = OrbitMacStageOverviewLogic.cleanBackgroundOutputPreview(task.outputPreview)
        let logPath = task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasLogPath = logPath.map { !$0.isEmpty } ?? false
        let hasDetails = (task.command?.isEmpty == false) || cleanedPreview != nil || hasLogPath

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Button {
                    if hasDetails { onToggleExpand() }
                } label: {
                    HStack(spacing: 7) {
                        if isTimerTask {
                            Image(systemName: "timer")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(isRunning ? palette.accentSky : Color(nsColor: .secondaryLabelColor))
                                .frame(width: 14, height: 14)
                        } else if isRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.7)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "terminal")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                .frame(width: 14, height: 14)
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(task.title.isEmpty ? task.subtitle : task.title)
                                .font(.system(size: 12.5, weight: .regular))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .lineLimit(1)

                            if isTimerTask && !task.subtitle.isEmpty && task.subtitle != task.title {
                                Text(task.subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        if isRunning, let startedAtMs = task.startedAtMs {
                            if OrbitMacAppVisibilityState.shared.isVisible {
                                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                                    let elapsed = max(0, nowMs - startedAtMs)
                                    if elapsed >= 1_000 {
                                        Text(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: elapsed))
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    }
                                }
                            } else {
                                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                                let elapsed = max(0, nowMs - startedAtMs)
                                if elapsed >= 1_000 {
                                    Text(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: elapsed))
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, isTimerTask && !task.subtitle.isEmpty && task.subtitle != task.title ? 4 : 0)
                    .frame(minHeight: 27)
                    .background(
                        isHovered && hasDetails ? Color(nsColor: .quaternarySystemFill) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let logPath, !logPath.isEmpty, isHovered || isExpanded {
                    OrbitOverviewIconButton(
                        symbol: "doc.plaintext",
                        tooltip: OrbitL10n.tr("Open Log")
                    ) {
                        onOpenLog(logPath)
                    }
                }
            }
            .onHover { isHovered = $0 }

            if isExpanded && hasDetails {
                VStack(alignment: .leading, spacing: 5) {
                    if let command = task.command, !command.isEmpty {
                        Text(command)
                            .font(
                                isTimerTask
                                    ? .system(size: 11)
                                    : .system(size: 10.5, design: .monospaced)
                            )
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .lineLimit(3)
                    }
                    if let preview = cleanedPreview {
                        Text(preview)
                            .font(
                                isTimerTask
                                    ? .system(size: 11)
                                    : .system(size: 10.5, design: .monospaced)
                            )
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .lineLimit(6)
                    }
                    if let logPath, !logPath.isEmpty {
                        HStack {
                            Spacer()
                            Button {
                                onOpenLog(logPath)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.plaintext")
                                        .font(.system(size: 10))
                                    Text(OrbitL10n.tr("Open Log"))
                                        .font(.system(size: 11, weight: .medium))
                                }
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .quaternarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 6)
            }
        }
    }
}

// MARK: - Tier 2 & 3 Rows (PRs, Artifacts, Links, Side Questions, Touched Files)

private struct OrbitOverviewPullRequestRow: View {
    let pr: FfiSessionPullRequest
    let onOpen: () -> Void

    @State private var isHovered: Bool = false

    private var displayTitle: String {
        if let title = pr.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return "\(pr.repo)#\(pr.number)"
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 7) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 15, height: 15)

                Text(displayTitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("#\(pr.number)")
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .background(
                isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(pr.url)
    }
}

private struct OrbitOverviewArtifactRow: View {
    let artifact: FfiArtifactSummary
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Image(systemName: symbolForKind(artifact.kind))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 15, height: 15)

                Text(artifact.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if artifact.version > 1 {
                    Text("v\(artifact.version)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .background(
                isSelected
                    ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.18)
                    : (isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private func symbolForKind(_ kind: FfiArtifactKind) -> String {
        switch kind {
        case .html: return "globe"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .markdown: return "doc.richtext"
        case .svg: return "photo"
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .mcpApp: return "app.badge"
        }
    }
}

private struct OrbitOverviewLinkRow: View {
    let item: OrbitOverviewLinkItem
    let isSelected: Bool
    let onOpen: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 7) {
                Image(systemName: item.kind == .local ? "globe" : "link")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 15, height: 15)

                Text(item.label)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Image(systemName: item.kind == .local ? "arrow.right" : "arrow.up.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .background(
                isSelected
                    ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.18)
                    : (isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(item.url)
    }
}

public struct OrbitOverviewSideQuestionEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let storageKey: String
    public let threadKey: String
    public let threadLabel: String?
    public let text: String
    public let isStreaming: Bool

    public init(
        id: String,
        storageKey: String,
        threadKey: String,
        threadLabel: String?,
        text: String,
        isStreaming: Bool
    ) {
        self.id = id
        self.storageKey = storageKey
        self.threadKey = threadKey
        self.threadLabel = threadLabel
        self.text = text
        self.isStreaming = isStreaming
    }
}

public enum OrbitOverviewSideQuestionAggregationLogic {
    public static func collectEntries(
        hostId: String,
        agentId: String,
        sideQuestionsByThreadKey: [String: [OrbitSideQuestionMessage]],
        streamingByThreadKey: [String: Bool],
        legacyMessages: [OrbitSideQuestionMessage],
        legacyIsStreaming: Bool
    ) -> (entries: [OrbitOverviewSideQuestionEntry], anyStreaming: Bool) {
        let trimmedAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = (trimmedAgent.isEmpty || trimmedAgent == OrbitSessionScopeKey.draftAgentId) ? "" : trimmedAgent
        let prefix = "\(hostId)::\(cleanAgent)::"

        struct ThreadBucket {
            let storageKey: String
            let threadKey: String
            let userMessages: [OrbitSideQuestionMessage]
            let isStreaming: Bool
        }

        var bucketsByThreadKey: [String: ThreadBucket] = [:]
        for (storageKey, messages) in sideQuestionsByThreadKey where storageKey.hasPrefix(prefix) {
            let suffix = String(storageKey.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let threadKey = suffix.isEmpty ? "default" : suffix
            let userMessages = messages.filter {
                $0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let isStreaming = streamingByThreadKey[storageKey] ?? false
            guard !userMessages.isEmpty || isStreaming else { continue }
            bucketsByThreadKey[threadKey] = ThreadBucket(
                storageKey: storageKey,
                threadKey: threadKey,
                userMessages: userMessages,
                isStreaming: isStreaming
            )
        }

        // Preserve backward compatibility with legacy single-thread mirror when scoped storage is empty.
        if bucketsByThreadKey["default"] == nil {
            let legacyUserMessages = legacyMessages.filter {
                $0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if !legacyUserMessages.isEmpty {
                let defaultStorageKey = "\(prefix)default"
                bucketsByThreadKey["default"] = ThreadBucket(
                    storageKey: defaultStorageKey,
                    threadKey: "default",
                    userMessages: legacyUserMessages,
                    isStreaming: streamingByThreadKey[defaultStorageKey] ?? legacyIsStreaming
                )
            }
        }

        let orderedBuckets = bucketsByThreadKey.values.sorted { lhs, rhs in
            if lhs.isStreaming != rhs.isStreaming {
                return lhs.isStreaming && !rhs.isStreaming
            }
            if lhs.threadKey == "default" && rhs.threadKey != "default" {
                return true
            }
            if rhs.threadKey == "default" && lhs.threadKey != "default" {
                return false
            }
            return lhs.threadKey < rhs.threadKey
        }

        let showThreadBadges = orderedBuckets.count > 1
        var entries: [OrbitOverviewSideQuestionEntry] = []
        var anyStreaming = false

        for (bucketIndex, bucket) in orderedBuckets.enumerated() {
            if bucket.isStreaming {
                anyStreaming = true
            }
            let badge: String? = {
                guard showThreadBadges else { return nil }
                return bucket.threadKey == "default" ? "/btw" : "#\(bucketIndex + 1)"
            }()
            let reversedMessages = Array(bucket.userMessages.reversed())
            for (msgIdx, msg) in reversedMessages.enumerated() {
                entries.append(
                    OrbitOverviewSideQuestionEntry(
                        id: "\(bucket.storageKey)::\(msg.id)",
                        storageKey: bucket.storageKey,
                        threadKey: bucket.threadKey,
                        threadLabel: badge,
                        text: msg.text,
                        isStreaming: bucket.isStreaming && msgIdx == 0
                    )
                )
            }
        }

        return (entries, anyStreaming)
    }
}

private struct OrbitOverviewSideQuestionRow: View {
    let text: String
    var threadLabel: String? = nil
    let isStreaming: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                if isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 15, height: 15)
                } else {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .frame(width: 15, height: 15)
                }

                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let threadLabel, !threadLabel.isEmpty {
                    Text(threadLabel)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .background(
                isSelected
                    ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.18)
                    : (isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct OrbitOverviewTouchedFileRow: View {
    let file: OrbitOverviewTouchedFileItem
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .padding(.leading, 2)

                HStack(spacing: 4) {
                    Text(file.basename)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)

                    if let dirHint = file.dirHint, !dirHint.isEmpty {
                        Text(dirHint)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }

                Spacer(minLength: 4)

                if file.additions > 0 || file.deletions > 0 {
                    OrbitOverviewDiffStat(
                        additions: Int(file.additions),
                        deletions: Int(file.deletions),
                        palette: palette
                    )
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                isSelected
                    ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.18)
                    : (isHovered ? Color(nsColor: .quaternarySystemFill) : Color.clear),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(file.displayPath)
    }

    private var dotColor: Color {
        switch file.action {
        case .created: return palette.added
        case .edited: return palette.accentSky
        case .read: return Color(nsColor: .tertiaryLabelColor)
        }
    }
}
