import SwiftUI

// MARK: - Wide iPad Persistent 304pt Personal Agent Briefing Rail (H-07, H-08)

struct PersonalAgentBriefingRailView: View {
    @ObservedObject var store: OrbitIosStore
    var dismissOnNavigate: Bool = false
    let onClose: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var briefing: FfiPersonalAgentBriefing? = nil
    @State private var activityEntries: [FfiPersonalAgentActivityEntry] = []
    @State private var isLoading: Bool = false
    @State private var awayBannerDismissed: Bool = false
    @State private var collapsedNeedsYou: Bool = false
    @State private var collapsedInProgress: Bool = false
    @State private var collapsedWaiting: Bool = false
    @State private var collapsedCompleted: Bool = false
    @State private var collapsedHandled: Bool = false
    @State private var collapsedHosts: Bool = false
    @State private var showAllInProgress: Bool = false
    @State private var showAllWaiting: Bool = false
    @State private var showAllCompleted: Bool = false
    @State private var showAllActivity: Bool = false
    @State private var expandedActivityKeys: Set<String> = []
    @State private var confirmBatchApprove: Bool = false
    @State private var isBatchApproving: Bool = false
    @State private var isArchivingDone: Bool = false

    private static let defaultVisibleWorkers = 5
    private static let defaultVisibleWaiting = 3
    private static let defaultVisibleActivity = 5

    private var refreshKey: String {
        var totalAgents = 0
        var runningCount = 0
        var awaitingCount = 0
        var archivedCount = 0
        for detail in store.hostDetailsByHostId.values {
            totalAgents += detail.agents.count
            for agent in detail.agents {
                if agent.isRunning { runningCount += 1 }
                if agent.isAwaitingPermission { awaitingCount += 1 }
            }
            archivedCount += detail.archivedAgents.count
        }
        let onlineHosts = store.hosts.reduce(0) { count, host in
            switch host.connectionState {
            case .onlineDirect, .onlineRelay: return count + 1
            case .connectingDirect, .connectingRelay, .disconnected: return count
            }
        }
        return "\(store.selectedHostId ?? "")|\(store.selectedAgentId ?? "")|\(primaryRouterHostId ?? "")|\(store.totalPendingApprovals)|\(store.hosts.count)|\(onlineHosts)|\(store.hostDetailsByHostId.count)|\(totalAgents)|\(runningCount)|\(awaitingCount)|\(archivedCount)"
    }

    private var primaryRouterHostId: String? {
        store.primaryRouterCandidate?.hostId
            ?? store.routerHostCandidates.first(where: { $0.routerEnabled })?.hostId
            ?? store.selectedHostId
    }

    private var needsYouItems: [FfiBriefingDecision] {
        briefing?.needsYou ?? []
    }

    private var batchEligibleItems: [FfiBriefingDecision] {
        needsYouItems.filter { item in
            item.batchEligible
                && !item.humanOnly
                && item.kind == .permission
                && !(item.requestId ?? "").isEmpty
        }
    }

    private var allWorkers: [FfiBriefingWorker] {
        guard let b = briefing else { return [] }
        var seen = Set<String>()
        var list: [FfiBriefingWorker] = []
        func appendIfNew(_ worker: FfiBriefingWorker) {
            let key = "\(worker.hostId)::\(worker.agentId)"
            if seen.insert(key).inserted {
                list.append(worker)
            }
        }
        for mission in b.missions {
            appendIfNew(mission.root)
            for child in mission.workers {
                appendIfNew(child)
            }
        }
        for other in b.otherActive {
            appendIfNew(other)
        }
        return list
    }

    private var inProgressWorkers: [FfiBriefingWorker] {
        allWorkers.filter { $0.state == .running || $0.state == .awaiting }
    }

    private var completedWorkers: [FfiBriefingWorker] {
        allWorkers.filter { $0.state == .done || $0.state == .idle || $0.state == .error }
    }

    private var waitingItems: [FfiBriefingWaitItem] {
        briefing?.waiting ?? []
    }

    private var hostItems: [FfiBriefingHost] {
        briefing?.hosts ?? []
    }

    private func computeAvatarAssignments(
        decisions: [FfiBriefingDecision],
        workers: [FfiBriefingWorker]
    ) -> [String: OrbitSubagentAvatarAsset] {
        var seeds: [String] = []
        var seen = Set<String>()
        func add(_ id: String) {
            if seen.insert(id).inserted {
                seeds.append(id)
            }
        }
        for item in decisions { add(item.agentId) }
        for worker in workers { add(worker.agentId) }
        return OrbitSubagentAvatarRoster.assign(seeds: seeds)
    }

    private var hasAnyWorkSection: Bool {
        !needsYouItems.isEmpty
            || !inProgressWorkers.isEmpty
            || !waitingItems.isEmpty
            || !completedWorkers.isEmpty
            || !activityEntries.isEmpty
    }

    var body: some View {
        let decisions = needsYouItems
        let workers = allWorkers
        let avatars = computeAvatarAssignments(decisions: decisions, workers: workers)

        VStack(spacing: 0) {
            headerBar
            OrbitHairline()
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    awayBanner
                    needsYouSection(decisions: decisions, avatars: avatars)
                    inProgressSection(avatars: avatars)
                    waitingSection
                    completedSection(avatars: avatars)
                    handledForYouSection

                    if !hasAnyWorkSection && hostItems.count <= 1 && !isLoading {
                        Text(OrbitL10n.tr("All quiet"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, OrbitSpacing.xl)
                    }

                    hostsSection
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.md)
            }
            .refreshable {
                await loadBriefing(showSpinner: false)
            }
        }
        .background(palette.canvas)
        .task(id: refreshKey) {
            if briefing != nil {
                do {
                    try await Task.sleep(nanoseconds: 180_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
            }
            await loadBriefing(showSpinner: briefing == nil)
        }
        .alert(
            OrbitL10n.fmt("Approve %d low-risk requests?", batchEligibleItems.count),
            isPresented: $confirmBatchApprove
        ) {
            Button(OrbitL10n.tr("Approve All")) {
                executeBatchApprove()
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Plans and high-risk actions always require individual review."))
        }
    }

    private var headerBar: some View {
        HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: "sparkles")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Text(OrbitL10n.tr("Briefing"))
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if isLoading {
                OrbitSpinnerRingView(color: palette.fgMuted, size: 12)
                    .padding(.trailing, 4)
            }

            Button {
                OrbitHaptics.trigger(.selection)
                Task { await loadBriefing(showSpinner: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Refresh Briefing"))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 32, height: 32)
                    .background(palette.subtleFill, in: Circle())
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Hide Briefing"))
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, OrbitSpacing.xs)
        .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
        .frame(minHeight: OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2)
        .background(palette.canvas)
    }

    @ViewBuilder
    private var awayBanner: some View {
        if let since = briefing?.sinceLastVisit,
           !awayBannerDismissed,
           (since.completed > 0 || since.autoHandled > 0) {
            let summary: String = {
                if since.completed > 0 && since.autoHandled > 0 {
                    return OrbitL10n.fmt("%d completed · %d auto-handled", Int(since.completed), Int(since.autoHandled))
                } else if since.completed > 0 {
                    return OrbitL10n.fmt("%d completed while away", Int(since.completed))
                } else {
                    return OrbitL10n.fmt("%d auto-handled while away", Int(since.autoHandled))
                }
            }()

            HStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)

                Text(summary)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                Button {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        awayBannerDismissed = true
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Dismiss"))
            }
            .padding(.leading, OrbitSpacing.sm + 2)
            .padding(.trailing, OrbitSpacing.xs)
            .padding(.vertical, OrbitSpacing.xs)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - Section 1: Needs You

    @ViewBuilder
    private func needsYouSection(
        decisions: [FfiBriefingDecision],
        avatars: [String: OrbitSubagentAvatarAsset]
    ) -> some View {
        if !decisions.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)

                    Text(OrbitL10n.tr("Needs You"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)

                    Text("\(decisions.count)")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.warning.opacity(0.85))

                    Spacer(minLength: 4)

                    if !batchEligibleItems.isEmpty {
                        Button {
                            OrbitHaptics.trigger(.action)
                            confirmBatchApprove = true
                        } label: {
                            Text(OrbitL10n.fmt("Approve %d", batchEligibleItems.count))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.onPrimary)
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(palette.primary, in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBatchApproving)
                    }

                    BriefingSectionCollapseButton(collapsed: $collapsedNeedsYou)
                }

                if !collapsedNeedsYou {
                    VStack(spacing: OrbitSpacing.sm) {
                        ForEach(decisions, id: \.key) { decision in
                            BriefingDecisionCardView(
                                store: store,
                                decision: decision,
                                avatar: avatars[decision.agentId],
                                showHostMeta: hostItems.count > 1,
                                onOpenSession: openSession,
                                onResolveDecision: { reqId, verdict in
                                    Task {
                                        _ = await store.resolveChildPermissionAsync(
                                            hostId: decision.hostId,
                                            agentId: decision.agentId,
                                            requestId: reqId,
                                            decision: verdict
                                        )
                                        await loadBriefing(showSpinner: false)
                                    }
                                }
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 2: In Progress

    @ViewBuilder
    private func inProgressSection(avatars: [String: OrbitSubagentAvatarAsset]) -> some View {
        if !inProgressWorkers.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    if collapsedInProgress {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 11)
                    }

                    Text(OrbitL10n.tr("In Progress"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(inProgressWorkers.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    BriefingSectionCollapseButton(collapsed: $collapsedInProgress)
                }

                if !collapsedInProgress {
                    let visible = showAllInProgress
                        ? inProgressWorkers
                        : Array(inProgressWorkers.prefix(Self.defaultVisibleWorkers))
                    VStack(spacing: 2) {
                        ForEach(visible, id: \.self) { worker in
                            BriefingWorkerRowView(
                                store: store,
                                worker: worker,
                                avatar: avatars[worker.agentId],
                                showHostMeta: hostItems.count > 1,
                                onOpenSession: openSession
                            )
                        }
                        if inProgressWorkers.count > Self.defaultVisibleWorkers {
                            BriefingShowMoreToggle(
                                expanded: $showAllInProgress,
                                hiddenCount: inProgressWorkers.count - Self.defaultVisibleWorkers
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 3: Waiting

    @ViewBuilder
    private var waitingSection: some View {
        if !waitingItems.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Image(systemName: "alarm")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.accentSky)

                    Text(OrbitL10n.tr("Waiting"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(waitingItems.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    BriefingSectionCollapseButton(collapsed: $collapsedWaiting)
                }

                if !collapsedWaiting {
                    let visible = showAllWaiting
                        ? waitingItems
                        : Array(waitingItems.prefix(Self.defaultVisibleWaiting))
                    VStack(spacing: 4) {
                        ForEach(visible, id: \.key) { item in
                            BriefingWaitRowView(item: item) {
                                if let pa = briefing?.personalAgent,
                                   item.hostId == pa.hostId && item.agentId == pa.agentId {
                                    OrbitHaptics.trigger(.selection)
                                    store.presentSheetSafely(.automations)
                                } else {
                                    openSession(hostId: item.hostId, agentId: item.agentId)
                                }
                            }
                        }

                        if waitingItems.count > Self.defaultVisibleWaiting {
                            BriefingShowMoreToggle(
                                expanded: $showAllWaiting,
                                hiddenCount: waitingItems.count - Self.defaultVisibleWaiting
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 4: Completed

    @ViewBuilder
    private func completedSection(avatars: [String: OrbitSubagentAvatarAsset]) -> some View {
        if !completedWorkers.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Completed"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(completedWorkers.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    Button {
                        archiveCompletedWorkers()
                    } label: {
                        Text(OrbitL10n.tr("Archive Done"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isArchivingDone)

                    BriefingSectionCollapseButton(collapsed: $collapsedCompleted)
                }

                if !collapsedCompleted {
                    let visible = showAllCompleted
                        ? completedWorkers
                        : Array(completedWorkers.prefix(Self.defaultVisibleWorkers))
                    VStack(spacing: 2) {
                        ForEach(visible, id: \.self) { worker in
                            BriefingWorkerRowView(
                                store: store,
                                worker: worker,
                                avatar: avatars[worker.agentId],
                                showHostMeta: hostItems.count > 1,
                                onOpenSession: openSession
                            )
                        }
                        if completedWorkers.count > Self.defaultVisibleWorkers {
                            BriefingShowMoreToggle(
                                expanded: $showAllCompleted,
                                hiddenCount: completedWorkers.count - Self.defaultVisibleWorkers
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 5: Handled for You

    @ViewBuilder
    private var handledForYouSection: some View {
        if !activityEntries.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Handled for You"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(activityEntries.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    BriefingSectionCollapseButton(collapsed: $collapsedHandled)
                }

                if !collapsedHandled {
                    let visible = showAllActivity
                        ? activityEntries
                        : Array(activityEntries.prefix(Self.defaultVisibleActivity))
                    VStack(spacing: 4) {
                        ForEach(visible, id: \.self) { entry in
                            let entryKey = "\(entry.seq):\(entry.timestampMs)"
                            let isExpanded = expandedActivityKeys.contains(entryKey)
                            BriefingActivityRowView(
                                entry: entry,
                                isExpanded: isExpanded,
                                onToggleExpand: {
                                    guard !entry.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                        return
                                    }
                                    OrbitHaptics.trigger(.selection)
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                        if isExpanded {
                                            expandedActivityKeys.remove(entryKey)
                                        } else {
                                            expandedActivityKeys.insert(entryKey)
                                        }
                                    }
                                },
                                onOpenSession: { targetAgentId in
                                    let targetHost = (entry.hostId?.isEmpty == false ? entry.hostId : nil)
                                        ?? primaryRouterHostId
                                        ?? store.selectedHostId
                                        ?? ""
                                    if !targetHost.isEmpty {
                                        openSession(hostId: targetHost, agentId: targetAgentId)
                                    }
                                }
                            )
                        }

                        if activityEntries.count > Self.defaultVisibleActivity {
                            BriefingShowMoreToggle(
                                expanded: $showAllActivity,
                                hiddenCount: activityEntries.count - Self.defaultVisibleActivity
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 6: Hosts (multi-host only)

    @ViewBuilder
    private var hostsSection: some View {
        if hostItems.count > 1 {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Hosts"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Spacer(minLength: 4)

                    if let counts = briefing?.counts {
                        Text("\(counts.hostsOnline)/\(counts.hostsTotal)")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                    }

                    BriefingSectionCollapseButton(collapsed: $collapsedHosts)
                }

                if !collapsedHosts {
                    OrbitFlowLayout(spacing: 6, rowSpacing: 2, alignment: .leading) {
                        ForEach(hostItems, id: \.hostId) { host in
                            BriefingHostChipView(host: host, allHosts: store.hosts) {
                                OrbitHaptics.trigger(.selection)
                                store.selectHost(host.hostId)
                                if dismissOnNavigate { onClose() }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Data Loading & Actions

    private func openSession(hostId: String, agentId: String) {
        OrbitHaptics.trigger(.selection)
        store.selectAgent(hostId: hostId, agentId: agentId)
        store.markAgentReadOnCore(hostId: hostId, agentId: agentId)
        if dismissOnNavigate {
            onClose()
        }
    }

    private func loadBriefing(showSpinner: Bool) async {
        if showSpinner {
            isLoading = true
        }
        let targetRouterHost = primaryRouterHostId
        let fetchedBriefing = await store.fetchPersonalAgentBriefing(primaryRouterHostId: targetRouterHost)
        guard !Task.isCancelled else {
            isLoading = false
            return
        }
        self.briefing = fetchedBriefing

        if let activityHost = fetchedBriefing?.personalAgent?.hostId ?? targetRouterHost,
           !activityHost.isEmpty {
            let outcome = await store.fetchPersonalAgentActivity(hostId: activityHost, limit: 30)
            guard !Task.isCancelled else {
                isLoading = false
                return
            }
            if case let .success(entries) = outcome {
                self.activityEntries = entries
            }
        } else {
            self.activityEntries = []
        }
        isLoading = false
    }

    private func archiveCompletedWorkers() {
        let targets = completedWorkers
        guard !targets.isEmpty, !isArchivingDone else { return }
        OrbitHaptics.trigger(.action)

        if targets.count == 1, let only = targets.first {
            isArchivingDone = true
            store.archiveSession(only.agentId, hostId: only.hostId)
            Task { @MainActor in
                defer { isArchivingDone = false }
                do {
                    try await Task.sleep(nanoseconds: 200_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await loadBriefing(showSpinner: false)
            }
            return
        }

        guard let coreRef = store.core else { return }
        isArchivingDone = true
        let pairs: [(hostId: String, agentId: String)] = targets.map { ($0.hostId, $0.agentId) }
        let affectedHosts = Set(targets.map(\.hostId))

        Task { @MainActor in
            defer { isArchivingDone = false }
            await Task.detached(priority: .userInitiated) {
                for pair in pairs {
                    coreRef.archiveAgent(hostId: pair.hostId, agentId: pair.agentId)
                }
            }.value
            guard !Task.isCancelled else { return }
            let selectedWasArchived = pairs.contains {
                $0.hostId == store.selectedHostId && $0.agentId == store.selectedAgentId
            }
            if selectedWasArchived {
                store.startNewSessionDraft()
            }
            for hid in affectedHosts {
                store.reloadHostDetail(hid)
            }
            store.refreshSidebar()
            OrbitHaptics.trigger(.success)
            store.showToast(OrbitL10n.fmt("Archived %d sessions", pairs.count))
            await loadBriefing(showSpinner: false)
        }
    }

    private func executeBatchApprove() {
        let targets = batchEligibleItems
        guard !targets.isEmpty, !isBatchApproving else { return }
        isBatchApproving = true
        let grouped = Dictionary(grouping: targets, by: \.hostId)
        Task { @MainActor in
            defer { isBatchApproving = false }
            var totalResolved: UInt64 = 0
            for (hid, items) in grouped {
                let reqIds: [FfiPermissionRequestId] = items.compactMap { item in
                    guard let rid = item.requestId, !rid.isEmpty else { return nil }
                    return FfiPermissionRequestId(agentId: item.agentId, permissionRequestId: rid)
                }
                guard !reqIds.isEmpty else { continue }
                let outcome = await store.runScopedCoreRpc(hostId: hid) { core, resolvedHostId in
                    try core.resolvePermissionsBatch(hostId: resolvedHostId, items: reqIds, decision: "allow")
                }
                if case let .success(res) = outcome {
                    totalResolved += res.resolvedCount
                }
            }
            if totalResolved > 0 {
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.fmt("Approved %d", Int(totalResolved)))
            }
            await loadBriefing(showSpinner: false)
        }
    }
}
