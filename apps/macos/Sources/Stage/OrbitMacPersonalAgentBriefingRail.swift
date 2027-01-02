import AppKit
import Observation
import SwiftUI

// MARK: - 304pt Docked Personal Agent Briefing Rail (`OrbitMacPersonalAgentBriefingRail`)

public struct OrbitMacPersonalAgentBriefingRail: View {
    public static let railWidth: CGFloat = 304

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let showsAwayBanner: Bool
    public let isDocked: Bool
    public let onClose: (() -> Void)?
    public let onOpenSettings: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activityController = OrbitPersonalAgentActivityController()
    @State private var showAllInProgress: Bool = false
    @State private var showAllCompleted: Bool = false
    @State private var showAllActivity: Bool = false
    @State private var expandedActivitySeqs: Set<UInt64> = []
    @State private var isApprovingLowRiskBatch: Bool = false
    @State private var isArchivingDoneBatch: Bool = false

    private enum BriefingSectionID: String, Hashable {
        case needsYou = "briefing_needs_you"
        case inProgress = "briefing_in_progress"
        case waiting = "briefing_waiting"
        case completed = "briefing_completed"
        case handledForYou = "briefing_handled"
        case hosts = "briefing_hosts"
    }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        showsAwayBanner: Bool = true,
        isDocked: Bool = true,
        onClose: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.showsAwayBanner = showsAwayBanner
        self.isDocked = isDocked
        self.onClose = onClose
        self.onOpenSettings = onOpenSettings
    }

    private var activeActivityHostId: String? {
        store.resolvedPersonalAgentRef?.hostId
            ?? store.sidebarPrefs.primaryRouterHostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
    }

    private var activityTriggerSignature: String {
        let pa = store.resolvedPersonalAgentRef
        let detail = activeActivityHostId.flatMap { store.fleet.hostDetailsById[$0] }
        let paSeq: UInt64 = {
            guard let pa, let detail else { return 0 }
            return detail.agents.first(where: { $0.agentId == pa.agentId })?.latestSeq ?? 0
        }()
        let needsYouSig = (store.personalAgentBriefing?.needsYou ?? []).map(\.key).joined(separator: ",")
        let hostEpoch = OrbitPersonalAgentActivityController.hostEpoch(for: detail)
        return "\(activeActivityHostId ?? "")|\(hostEpoch)|\(paSeq)|\(needsYouSig)|\(store.fleet.hostDetailsById.count)"
    }

    public var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let briefing = store.personalAgentBriefing
        let paRef = briefing?.personalAgent

        let rawActivity = activityController.entries(for: activeActivityHostId)
        let filteredActivity = OrbitPersonalAgentActivityController.filterActivityForPersonalAgent(
            entries: rawActivity,
            briefing: briefing,
            personalAgent: paRef,
            sourceHostId: activeActivityHostId
        )

        let liveIndex = OrbitBriefingBridgeHelpers.buildLiveAgentsIndex(
            hostDetailsById: store.fleet.hostDetailsById
        )

        let domainMissions: [OrbitBriefingMissionRecord] = (briefing?.missions ?? []).map { mission in
            OrbitBriefingMissionRecord(
                root: OrbitBriefingBridgeHelpers.toDomainWorker(mission.root),
                workers: mission.workers.map(OrbitBriefingBridgeHelpers.toDomainWorker)
            )
        }
        let domainOtherActive: [OrbitBriefingWorkerRecord] = (briefing?.otherActive ?? []).map(
            OrbitBriefingBridgeHelpers.toDomainWorker
        )
        let domainNeedsYou: [OrbitBriefingDecisionRecord] = (briefing?.needsYou ?? []).map { decision in
            OrbitBriefingDecisionRecord(
                hostId: decision.hostId,
                agentId: decision.agentId,
                dispatchedByPersonalAgent: decision.dispatchedByPersonalAgent
            )
        }

        let partitioned = OrbitPersonalAgentBriefingModel.partitionBriefingWorkers(
            missions: domainMissions,
            otherActive: domainOtherActive,
            needsYou: domainNeedsYou,
            liveAgentsByKey: liveIndex.liveByKey,
            archivedKeys: liveIndex.archivedKeys
        )

        // Lookup table to recover rich FfiBriefingWorker metadata (provider, stepPreview, updatedAtMs)
        let workerMetaByKey: [String: FfiBriefingWorker] = {
            var map: [String: FfiBriefingWorker] = [:]
            if let briefing {
                for m in briefing.missions {
                    map[OrbitPersonalAgentBriefingModel.workerKey(hostId: m.root.hostId, agentId: m.root.agentId)] = m.root
                    for w in m.workers {
                        map[OrbitPersonalAgentBriefingModel.workerKey(hostId: w.hostId, agentId: w.agentId)] = w
                    }
                }
                for w in briefing.otherActive {
                    map[OrbitPersonalAgentBriefingModel.workerKey(hostId: w.hostId, agentId: w.agentId)] = w
                }
            }
            return map
        }()

        let decisions = briefing?.needsYou ?? []
        let lowRiskBatchByHost = computeLowRiskBatchByHost(decisions: decisions)
        let lowRiskBatchTotal = lowRiskBatchByHost.values.reduce(0) { $0 + $1.count }

        // Collision-free animal avatar assignment across all briefing decisions & workers
        // (exact parity with Tauri `personal-agent-briefing-rail.tsx` `characterByAgentKey`).
        let avatarsByAgentId: [String: OrbitSubagentAvatarAsset] = {
            var seeds: [String] = []
            seeds.reserveCapacity(decisions.count + workerMetaByKey.count)
            for decision in decisions {
                seeds.append(decision.agentId)
            }
            for worker in workerMetaByKey.values {
                seeds.append(worker.agentId)
            }
            return OrbitSubagentAvatarRoster.assign(seeds: seeds)
        }()

        let waitingItems = briefing?.waiting ?? []
        let activeMonitors: [OrbitBriefingActiveMonitorEntry] = {
            var list: [OrbitBriefingActiveMonitorEntry] = []
            for (hostId, detail) in store.fleet.hostDetailsById {
                for mon in detail.monitorWatches where mon.status == .active || mon.status == .paused {
                    list.append(
                        OrbitBriefingActiveMonitorEntry(
                            key: "\(hostId)::\(mon.monitorId)",
                            hostId: hostId,
                            monitor: mon
                        )
                    )
                }
            }
            return list
        }()
        let nowSnapshotMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let hasLiveWaitingCountdown = waitingItems.contains { ($0.dueAtMs ?? 0) > nowSnapshotMs }

        let briefingHosts: [FfiBriefingHost] = {
            if let hosts = briefing?.hosts, !hosts.isEmpty {
                return hosts
            }
            return store.fleet.hosts.map { host in
                let online = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                return FfiBriefingHost(
                    hostId: host.hostId,
                    name: host.displayName,
                    online: online,
                    isPersonalAgentHost: host.hostId == paRef?.hostId
                )
            }
        }()

        VStack(spacing: 0) {
            // Rail Header
            HStack(spacing: 6) {
                Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                Text(OrbitL10n.tr("Briefing"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    .lineLimit(1)

                if let counts = briefing?.counts {
                    if counts.needsYou > 0 {
                        Text("\(counts.needsYou)")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.warning.opacity(0.14), in: Capsule())
                    }
                }

                Spacer(minLength: 4)

                if let paRef = store.resolvedPersonalAgentRef {
                    OrbitOverviewIconButton(
                        symbol: "terminal",
                        tooltip: OrbitL10n.tr("Open Host Terminal"),
                        isCircular: true,
                        action: {
                            store.openHostTerminal(hostId: paRef.hostId)
                        }
                    )

                    OrbitOverviewIconButton(
                        symbol: "arrow.clockwise",
                        tooltip: OrbitL10n.tr("Restart Session Runtime"),
                        isCircular: true,
                        action: {
                            Task { @MainActor in
                                await store.restartAgentRuntime(hostId: paRef.hostId, agentId: paRef.agentId)
                            }
                        }
                    )
                }

                if let onOpenSettings {
                    OrbitOverviewIconButton(
                        symbol: "gearshape",
                        tooltip: OrbitL10n.tr("Personal Agent Settings"),
                        isCircular: true,
                        action: onOpenSettings
                    )
                }

                if let onClose {
                    OrbitOverviewIconButton(
                        symbol: "xmark",
                        tooltip: OrbitL10n.tr("Close Briefing"),
                        isCircular: true,
                        action: onClose
                    )
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.top, 10)
            .padding(.bottom, 8)

            OrbitMacGlassSeparator(horizontalInset: 12)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 2) {
                    // Section 1: Away Banner (omitted when primary column already renders it)
                    if showsAwayBanner {
                        OrbitPersonalAgentAwayBanner(
                            store: store,
                            preferences: preferences,
                            activityEntries: filteredActivity
                        )
                        .padding(.bottom, 6)
                    }

                    // Section 2: Needs You (Safety-Gated Allow / Deny + PA Recommendation + Batch Low-Risk)
                    OrbitOverviewSection(
                        title: OrbitL10n.tr("Needs You"),
                        count: decisions.count,
                        isCollapsed: preferences.isOverviewSectionCollapsed(key: BriefingSectionID.needsYou.rawValue),
                        tone: decisions.isEmpty ? .default : .warning,
                        hasAlert: !decisions.isEmpty,
                        showTopDivider: false,
                        onToggle: { preferences.toggleOverviewSection(key: BriefingSectionID.needsYou.rawValue) },
                        headerActionVisibility: .always,
                        headerAction: {
                            if lowRiskBatchTotal > 0 {
                                Button {
                                    Task { @MainActor in
                                        await approveLowRiskBatch(lowRiskBatchByHost)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if isApprovingLowRiskBatch {
                                            OrbitMacActivitySpinner(.inline)
                                        }
                                        Text(OrbitL10n.fmt("Approve %d Low-Risk", lowRiskBatchTotal))
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    .foregroundStyle(palette.direct)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(palette.direct.opacity(0.13), in: Capsule())
                                }
                                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                .orbitPointingHandCursor(!isApprovingLowRiskBatch)
                                .disabled(isApprovingLowRiskBatch)
                            }
                        }
                    ) {
                        if decisions.isEmpty {
                            quietEmptyRow(OrbitL10n.tr("Nothing needs your decision right now"), palette: palette)
                        } else {
                            VStack(spacing: 6) {
                                ForEach(decisions, id: \.key) { decision in
                                    OrbitBriefingDecisionCard(
                                        decision: decision,
                                        avatarAsset: avatarsByAgentId[decision.agentId],
                                        palette: palette,
                                        onApprove: { token in
                                            guard let reqId = decision.requestId, !reqId.isEmpty else { return }
                                            store.resolveApproval(
                                                hostId: decision.hostId,
                                                agentId: decision.agentId,
                                                requestId: reqId,
                                                decision: token
                                            )
                                        },
                                        onDeny: { token in
                                            guard let reqId = decision.requestId, !reqId.isEmpty else { return }
                                            store.resolveApproval(
                                                hostId: decision.hostId,
                                                agentId: decision.agentId,
                                                requestId: reqId,
                                                decision: token
                                            )
                                        },
                                        onOpen: {
                                            store.selectSession(hostId: decision.hostId, agentId: decision.agentId)
                                        }
                                    )
                                }
                            }
                        }
                    }

                    // Section 3: In Progress (Live-Reconciled Missions & Workers)
                    let allRunning = partitioned.runningMissionWorkers + partitioned.runningOtherWorkers
                    OrbitOverviewSection(
                        title: OrbitL10n.tr("In Progress"),
                        count: allRunning.count,
                        isCollapsed: preferences.isOverviewSectionCollapsed(key: BriefingSectionID.inProgress.rawValue),
                        isRunning: !allRunning.isEmpty,
                        runningTone: .spinner,
                        showTopDivider: true,
                        onToggle: { preferences.toggleOverviewSection(key: BriefingSectionID.inProgress.rawValue) }
                    ) {
                        if allRunning.isEmpty {
                            quietEmptyRow(OrbitL10n.tr("No active workers running"), palette: palette)
                        } else {
                            let visible = showAllInProgress ? allRunning : Array(allRunning.prefix(6))
                            VStack(spacing: 3) {
                                ForEach(visible) { item in
                                    let meta = workerMetaByKey[item.key]
                                    let card = liveIndex.cardsByKey[item.key]
                                    OrbitBriefingWorkerRow(
                                        item: item,
                                        avatarAsset: avatarsByAgentId[item.worker.agentId],
                                        provider: card?.provider ?? meta?.provider ?? .claudeCode,
                                        model: card?.model,
                                        stepPreview: meta?.stepPreview ?? card?.statusLabel ?? "",
                                        palette: palette,
                                        reduceMotion: reduceMotion,
                                        onOpen: {
                                            store.selectSession(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        },
                                        onArchive: nil,
                                        onHarvest: nil
                                    )
                                }
                                if allRunning.count > 6 {
                                    OrbitOverviewExpandFooter(
                                        hiddenCount: allRunning.count - 6,
                                        isExpanded: showAllInProgress,
                                        onToggle: { showAllInProgress.toggle() }
                                    )
                                }
                            }
                        }
                    }

                    // Section 4: Waiting (Timers, Goals & Monitors with Gated 1s Countdown)
                    let waitingTotal = waitingItems.count + activeMonitors.count
                    if waitingTotal > 0 {
                        let hasPausedWaitingGoal = waitingItems.contains { item in
                            guard item.kind == .goal else { return false }
                            if let liveGoal = store.fleet.hostDetailsById[item.hostId]?.goalRuns.first(where: {
                                "goal:\(item.hostId):\($0.goalId)" == item.key || $0.agentId == item.agentId
                            }) {
                                return liveGoal.status == .paused
                            }
                            return item.detail.localizedCaseInsensitiveContains("paused")
                        }
                        let hasActiveWaitingGoalOrMonitor = !activeMonitors.isEmpty || waitingItems.contains { item in
                            item.kind == .goal && !item.detail.localizedCaseInsensitiveContains("paused")
                        }
                        OrbitOverviewSection(
                            title: OrbitL10n.tr("Waiting"),
                            count: waitingTotal,
                            isCollapsed: preferences.isOverviewSectionCollapsed(key: BriefingSectionID.waiting.rawValue),
                            isRunning: true,
                            hasAlert: hasPausedWaitingGoal,
                            runningTone: hasActiveWaitingGoalOrMonitor ? .emerald : .timer,
                            showTopDivider: true,
                            onToggle: { preferences.toggleOverviewSection(key: BriefingSectionID.waiting.rawValue) }
                        ) {
                            if hasLiveWaitingCountdown && OrbitMacAppVisibilityState.shared.isVisible,
                               let maxDueAtMs = waitingItems.compactMap(\.dueAtMs).filter({ $0 > nowSnapshotMs }).max() {
                                let endDate = Date(timeIntervalSince1970: Double(maxDueAtMs) / 1_000.0).addingTimeInterval(1.0)
                                TimelineView(OrbitBoundedCountdownSchedule(endDate: endDate)) { context in
                                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                                    OrbitBriefingWaitingListView(
                                        store: store,
                                        waitingItems: waitingItems,
                                        activeMonitors: activeMonitors,
                                        nowMs: nowMs,
                                        palette: palette,
                                        onStopMonitor: { hostId, monitorId in
                                            await stopMonitorWatch(hostId: hostId, monitorId: monitorId)
                                        }
                                    )
                                }
                            } else {
                                OrbitBriefingWaitingListView(
                                    store: store,
                                    waitingItems: waitingItems,
                                    activeMonitors: activeMonitors,
                                    nowMs: nowSnapshotMs,
                                    palette: palette,
                                    onStopMonitor: { hostId, monitorId in
                                        await stopMonitorWatch(hostId: hostId, monitorId: monitorId)
                                    }
                                )
                            }
                        }
                    }

                    // Section 5: Completed (Lineage + Archive & Harvest / Reclaim)
                    if !partitioned.completedWorkers.isEmpty {
                        let hasArchivableCompleted = !partitioned.archivableCompletedWorkers.isEmpty
                        OrbitOverviewSection(
                            title: OrbitL10n.tr("Completed"),
                            count: partitioned.completedWorkers.count,
                            isCollapsed: preferences.isOverviewSectionCollapsed(key: BriefingSectionID.completed.rawValue),
                            showTopDivider: true,
                            onToggle: { preferences.toggleOverviewSection(key: BriefingSectionID.completed.rawValue) },
                            headerActionVisibility: .hover,
                            hasHoverRevealedAction: hasArchivableCompleted,
                            headerAction: {
                                if hasArchivableCompleted {
                                    Button {
                                        Task { @MainActor in
                                            await archiveDoneBatch(
                                                workers: partitioned.archivableCompletedWorkers,
                                                cardsByKey: liveIndex.cardsByKey
                                            )
                                        }
                                    } label: {
                                        Text(OrbitL10n.tr("Archive Done"))
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(OrbitMacGlassVibrancy.subtlePillFill, in: Capsule())
                                    }
                                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                    .orbitPointingHandCursor(!isArchivingDoneBatch)
                                    .disabled(isArchivingDoneBatch)
                                }
                            }
                        ) {
                            let visible = showAllCompleted
                                ? partitioned.completedWorkers
                                : Array(partitioned.completedWorkers.prefix(5))
                            VStack(spacing: 3) {
                                ForEach(visible) { item in
                                    let meta = workerMetaByKey[item.key]
                                    let card = liveIndex.cardsByKey[item.key]
                                    let isTopLevel = card?.parentAgentId == nil
                                    OrbitBriefingWorkerRow(
                                        item: item,
                                        avatarAsset: avatarsByAgentId[item.worker.agentId],
                                        provider: card?.provider ?? meta?.provider ?? .claudeCode,
                                        model: card?.model,
                                        stepPreview: meta?.stepPreview ?? "",
                                        palette: palette,
                                        reduceMotion: reduceMotion,
                                        onOpen: {
                                            store.selectSession(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        },
                                        onArchive: item.archivable ? {
                                            store.archiveConversation(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        } : nil,
                                        onHarvest: (item.archivable && isTopLevel) ? {
                                            store.reclaimConversation(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        } : nil
                                    )
                                }
                                if partitioned.completedWorkers.count > 5 {
                                    OrbitOverviewExpandFooter(
                                        hiddenCount: partitioned.completedWorkers.count - 5,
                                        isExpanded: showAllCompleted,
                                        onToggle: { showAllCompleted.toggle() }
                                    )
                                }
                            }
                        }
                    }

                    // Section 6a: Handled For You (Chronological PA Autonomous Activity Feed)
                    OrbitOverviewSection(
                        title: OrbitL10n.tr("Handled For You"),
                        count: filteredActivity.count,
                        isCollapsed: preferences.isOverviewSectionCollapsed(key: BriefingSectionID.handledForYou.rawValue),
                        showTopDivider: true,
                        onToggle: { preferences.toggleOverviewSection(key: BriefingSectionID.handledForYou.rawValue) }
                    ) {
                        if activityController.isLoading(for: activeActivityHostId) && filteredActivity.isEmpty {
                            HStack(spacing: 6) {
                                OrbitMacActivitySpinner(.inline)
                                Text(OrbitL10n.tr("Loading router activity…"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        } else if let activityError = activityController.errorMessage(for: activeActivityHostId),
                                  filteredActivity.isEmpty
                        {
                            HStack(spacing: 6) {
                                Text(activityError)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.danger)
                                    .lineLimit(2)
                                Spacer()
                                Button(OrbitL10n.tr("Retry")) {
                                    Task { @MainActor in
                                        await triggerActivityRefresh(force: true)
                                    }
                                }
                                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                .orbitPointingHandCursor()
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(OrbitMacGlassVibrancy.subtlePillFill, in: Capsule())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        } else if filteredActivity.isEmpty {
                            quietEmptyRow(OrbitL10n.tr("No autonomous actions recorded yet"), palette: palette)
                        } else {
                            let visible = showAllActivity ? filteredActivity : Array(filteredActivity.prefix(5))
                            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                            VStack(spacing: 4) {
                                ForEach(visible, id: \.seq) { entry in
                                    OrbitBriefingActivityRow(
                                        entry: entry,
                                        nowMs: nowMs,
                                        isExpanded: expandedActivitySeqs.contains(entry.seq),
                                        palette: palette,
                                        onToggleExpand: {
                                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                                if expandedActivitySeqs.contains(entry.seq) {
                                                    expandedActivitySeqs.remove(entry.seq)
                                                } else {
                                                    expandedActivitySeqs.insert(entry.seq)
                                                }
                                            }
                                        },
                                        onOpenSession: {
                                            if let aid = entry.agentId, !aid.isEmpty {
                                                let hid = entry.hostId ?? activeActivityHostId ?? ""
                                                if !hid.isEmpty {
                                                    store.selectSession(hostId: hid, agentId: aid)
                                                }
                                            }
                                        }
                                    )
                                }
                                if filteredActivity.count > 5 {
                                    OrbitOverviewExpandFooter(
                                        hiddenCount: filteredActivity.count - 5,
                                        isExpanded: showAllActivity,
                                        onToggle: { showAllActivity.toggle() }
                                    )
                                }
                            }
                        }
                    }

                    // Section 6b: Fleet Hosts Strip
                    if !briefingHosts.isEmpty {
                        let onlineHostsCount = briefingHosts.filter(\.online).count
                        OrbitOverviewSection(
                            title: OrbitL10n.tr("briefing.hostsTitle", defaultValue: "Hosts"),
                            count: nil,
                            isCollapsed: preferences.isOverviewSectionCollapsed(key: BriefingSectionID.hosts.rawValue),
                            showTopDivider: true,
                            onToggle: { preferences.toggleOverviewSection(key: BriefingSectionID.hosts.rawValue) },
                            trailingMeta: {
                                Text("\(onlineHostsCount)/\(briefingHosts.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                            }
                        ) {
                            OrbitMacAdaptiveGridLayout(
                                minItemWidth: 118,
                                horizontalSpacing: 6,
                                verticalSpacing: 6
                            ) {
                                ForEach(briefingHosts, id: \.hostId) { host in
                                    Button {
                                        onOpenSettings?()
                                    } label: {
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(host.online ? palette.direct : OrbitMacGlassVibrancy.tertiaryLabel)
                                                .frame(width: 6, height: 6)
                                            Text(host.name)
                                                .font(.system(size: 11, weight: host.isPersonalAgentHost ? .semibold : .medium))
                                                .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                                                .lineLimit(1)
                                            if host.isPersonalAgentHost {
                                                Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(palette.direct)
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(
                                            host.isPersonalAgentHost ? palette.direct.opacity(0.11) : OrbitMacGlassVibrancy.subtlePillFill,
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .strokeBorder(
                                                    host.isPersonalAgentHost ? palette.direct.opacity(0.32) : OrbitMacGlassVibrancy.subtleBorder,
                                                    lineWidth: 0.5
                                                )
                                        )
                                    }
                                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                    .orbitPointingHandCursor()
                                    .help(
                                        host.isPersonalAgentHost
                                            ? OrbitL10n.fmt("%@ · Personal Agent Host", host.name)
                                            : host.name
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 6)
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .orbitGlassScrollEdgeEffect(.vertical)
        }
        .frame(width: Self.railWidth)
        .modifier(
            OrbitOverviewSurfaceModifier(
                isDocked: isDocked,
                cornerRadius: OrbitOverviewSurfaceStyle.cornerRadius,
                palette: palette
            )
        )
        .environment(\.orbitPalette, palette)
        .task(id: activityTriggerSignature) {
            await triggerActivityRefresh(force: false)
        }
    }

    @ViewBuilder
    private func quietEmptyRow(_ message: String, palette: OrbitPalette) -> some View {
        Text(message)
            .font(.system(size: 12))
            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
    }

    private func computeLowRiskBatchByHost(
        decisions: [FfiBriefingDecision]
    ) -> [String: [FfiPermissionRequestId]] {
        var byHost: [String: [FfiPermissionRequestId]] = [:]
        for decision in decisions {
            guard decision.kind == .permission,
                  decision.batchEligible,
                  !decision.humanOnly,
                  let reqId = decision.requestId,
                  !reqId.isEmpty
            else {
                continue
            }
            let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
                permissionRequestId: reqId,
                isPlanApproval: false,
                humanOnly: decision.humanOnly,
                riskLevelString: decision.riskLevel
            )
            guard policy.permitsInlineApproval else { continue }
            let risk = (decision.riskLevel ?? "low").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard risk == "low" || risk.isEmpty else { continue }
            byHost[decision.hostId, default: []].append(
                FfiPermissionRequestId(agentId: decision.agentId, permissionRequestId: reqId)
            )
        }
        return byHost
    }

    private func approveLowRiskBatch(_ byHost: [String: [FfiPermissionRequestId]]) async {
        guard !isApprovingLowRiskBatch, !byHost.isEmpty else { return }
        isApprovingLowRiskBatch = true
        defer { isApprovingLowRiskBatch = false }
        for (hostId, items) in byHost where !items.isEmpty {
            await store.resolvePermissionsBatchSafe(hostId: hostId, items: items, decision: "allow")
        }
        await store.refreshPersonalAgentBriefing(openIfDiscovered: false)
    }

    private func archiveDoneBatch(
        workers: [OrbitPartitionedBriefingWorker],
        cardsByKey: [String: FfiAgentCard]
    ) async {
        guard !isArchivingDoneBatch, !workers.isEmpty else { return }
        isArchivingDoneBatch = true
        defer { isArchivingDoneBatch = false }
        for item in workers {
            let isTopLevel = cardsByKey[item.key]?.parentAgentId == nil
            if isTopLevel {
                store.reclaimConversation(hostId: item.worker.hostId, agentId: item.worker.agentId)
            } else {
                store.archiveConversation(hostId: item.worker.hostId, agentId: item.worker.agentId)
            }
        }
    }

    private func stopMonitorWatch(hostId: String, monitorId: String) async {
        guard let core = store.session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.stopMonitorWatch(hostId: hostId, monitorId: monitorId)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Stopped monitor watch"), style: .info)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func triggerActivityRefresh(force: Bool) async {
        guard let hostId = activeActivityHostId,
              !hostId.isEmpty,
              let core = store.session?.core
        else {
            return
        }
        let epoch = OrbitPersonalAgentActivityController.hostEpoch(for: store.fleet.hostDetailsById[hostId])
        await activityController.refresh(hostId: hostId, hostEpoch: epoch, core: core, force: force)
    }
}
