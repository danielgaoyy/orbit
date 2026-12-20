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
        let agents = store.currentHostDetail?.agents ?? []
        let runningCount = agents.reduce(0) { $0 + ($1.isRunning ? 1 : 0) }
        let awaitingCount = agents.reduce(0) { $0 + ($1.isAwaitingPermission ? 1 : 0) }
        let archivedCount = store.currentHostDetail?.archivedAgents.count ?? 0
        let onlineHosts = store.hosts.reduce(0) { count, host in
            switch host.connectionState {
            case .onlineDirect, .onlineRelay: return count + 1
            case .connectingDirect, .connectingRelay, .disconnected: return count
            }
        }
        return "\(store.selectedHostId ?? "")|\(store.selectedAgentId ?? "")|\(primaryRouterHostId ?? "")|\(store.totalPendingApprovals)|\(store.hosts.count)|\(onlineHosts)|\(agents.count)|\(runningCount)|\(awaitingCount)|\(archivedCount)"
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

    private var avatarAssignments: [String: OrbitSubagentAvatarAsset] {
        var seeds: [String] = []
        var seen = Set<String>()
        func add(_ id: String) {
            if seen.insert(id).inserted {
                seeds.append(id)
            }
        }
        for item in needsYouItems { add(item.agentId) }
        for worker in allWorkers { add(worker.agentId) }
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
        VStack(spacing: 0) {
            headerBar
            OrbitHairline()
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    awayBanner
                    needsYouSection
                    inProgressSection
                    waitingSection
                    completedSection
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
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Dismiss"))
            }
            .padding(.horizontal, OrbitSpacing.sm + 2)
            .padding(.vertical, OrbitSpacing.sm)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - Section 1: Needs You

    @ViewBuilder
    private var needsYouSection: some View {
        if !needsYouItems.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)

                    Text(OrbitL10n.tr("Needs You"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)

                    Text("\(needsYouItems.count)")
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
                        }
                        .buttonStyle(.plain)
                        .disabled(isBatchApproving)
                    }

                    sectionCollapseButton(collapsed: $collapsedNeedsYou)
                }

                if !collapsedNeedsYou {
                    let avatars = avatarAssignments
                    VStack(spacing: OrbitSpacing.sm) {
                        ForEach(needsYouItems, id: \.key) { decision in
                            briefingDecisionCard(decision, avatar: avatars[decision.agentId])
                        }
                    }
                }
            }
        }
    }

    private func briefingDecisionCard(
        _ decision: FfiBriefingDecision,
        avatar: OrbitSubagentAvatarAsset?
    ) -> some View {
        let isDanger = decision.kind == .error
            || decision.riskLevel?.lowercased() == "high"
            || decision.riskLevel?.lowercased() == "critical"
        let liveAgent = resolveLiveAgent(hostId: decision.hostId, agentId: decision.agentId)
        let catalogs = store.detail(forHostId: decision.hostId)?.providerCatalogs ?? []
        let modelLabel = OrbitFormatters.compactAgentModelLabel(agent: liveAgent, catalogs: catalogs)
        let effortLabel = liveAgent?.effort.map(OrbitFormatters.compactEffortLabel)
        let statusLabel: String = {
            switch decision.kind {
            case .plan: return OrbitL10n.tr("Plan Review")
            case .error: return OrbitL10n.tr("Error")
            case .permission, .awaiting: return OrbitL10n.tr("Approval required")
            }
        }()

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Button {
                openSession(hostId: decision.hostId, agentId: decision.agentId)
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    CachedSubagentAvatarView(
                        seed: decision.agentId,
                        size: 24,
                        assetOverride: avatar,
                        statusDotColor: isDanger ? palette.danger : palette.warning
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(decision.agentTitle.isEmpty ? decision.agentId : decision.agentTitle)
                                .font(OrbitTypography.rowTitle(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            let elapsed = OrbitFormatters.briefingElapsedLabel(timestampMs: decision.updatedAtMs)
                            if !elapsed.isEmpty {
                                Text(elapsed)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgFaint)
                                    .fixedSize()
                            }
                        }

                        OrbitAgentMetaLineView(
                            provider: liveAgent?.provider ?? .claudeCode,
                            modelLabel: modelLabel,
                            effortLabel: effortLabel,
                            fallbackLabel: liveAgent.map(OrbitFormatters.agentFallbackProviderLabel) ?? OrbitL10n.tr("Agent"),
                            statusText: statusLabel,
                            statusColor: isDanger ? palette.danger : palette.warning,
                            statusEmphasis: true,
                            secondaryMeta: hostItems.count > 1
                                ? OrbitFormatters.compactHostLabel(
                                    hostId: decision.hostId,
                                    displayName: decision.hostName,
                                    in: store.hosts
                                )
                                : nil
                        )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !decision.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(decision.summary.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(2)
            }

            if let rec = decision.routerRecommendation {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            rec.decision.lowercased() == "deny"
                                ? OrbitL10n.tr("PA recommends Deny")
                                : OrbitL10n.tr("PA recommends Allow")
                        )
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(rec.decision.lowercased() == "deny" ? palette.danger : palette.direct)

                        if !rec.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(rec.reason.trimmingCharacters(in: .whitespacesAndNewlines))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(OrbitSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)

                if decision.kind == .permission, let reqId = decision.requestId, !reqId.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.warning)
                        store.resolveChildPermission(
                            childHostId: decision.hostId,
                            childAgentId: decision.agentId,
                            requestId: reqId,
                            decision: "deny"
                        )
                        Task { await loadBriefing(showSpinner: false) }
                    } label: {
                        Text(OrbitL10n.tr("Deny"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(palette.danger.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        OrbitHaptics.trigger(.success)
                        store.resolveChildPermission(
                            childHostId: decision.hostId,
                            childAgentId: decision.agentId,
                            requestId: reqId,
                            decision: "allow"
                        )
                        Task { await loadBriefing(showSpinner: false) }
                    } label: {
                        Text(OrbitL10n.tr("Allow"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(palette.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    openSession(hostId: decision.hostId, agentId: decision.agentId)
                } label: {
                    Text(decision.kind == .plan ? OrbitL10n.tr("Review") : OrbitL10n.tr("View"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(
            cornerRadius: 12,
            borderColor: (isDanger ? palette.danger : palette.warning).opacity(0.45),
            borderWidth: 0.75
        )
    }

    // MARK: - Section 2: In Progress

    @ViewBuilder
    private var inProgressSection: some View {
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

                    sectionCollapseButton(collapsed: $collapsedInProgress)
                }

                if !collapsedInProgress {
                    let avatars = avatarAssignments
                    let visible = showAllInProgress
                        ? inProgressWorkers
                        : Array(inProgressWorkers.prefix(Self.defaultVisibleWorkers))
                    VStack(spacing: 2) {
                        ForEach(visible, id: \.self) { worker in
                            briefingWorkerRow(worker, avatar: avatars[worker.agentId])
                        }
                        if inProgressWorkers.count > Self.defaultVisibleWorkers {
                            showMoreToggle(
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

                    sectionCollapseButton(collapsed: $collapsedWaiting)
                }

                if !collapsedWaiting {
                    let visible = showAllWaiting
                        ? waitingItems
                        : Array(waitingItems.prefix(Self.defaultVisibleWaiting))
                    VStack(spacing: 4) {
                        ForEach(visible, id: \.key) { item in
                            Button {
                                if let pa = briefing?.personalAgent,
                                   item.hostId == pa.hostId && item.agentId == pa.agentId {
                                    OrbitHaptics.trigger(.selection)
                                    store.presentSheetSafely(.automations)
                                } else {
                                    openSession(hostId: item.hostId, agentId: item.agentId)
                                }
                            } label: {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Image(systemName: waitIconName(item.kind))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(waitIconColor(item.kind))
                                        .frame(width: 16)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(item.title)
                                                .font(OrbitTypography.subhead(.medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)

                                            Spacer(minLength: 4)

                                            if let due = item.dueAtMs, due > 0 {
                                                Text(OrbitFormatters.waitCountdownLabel(dueAtMs: due))
                                                    .font(OrbitTypography.meta(.medium))
                                                    .foregroundStyle(palette.fgPrimary)
                                                    .fixedSize()
                                            }
                                        }

                                        if !item.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            Text(item.detail.trimmingCharacters(in: .whitespacesAndNewlines))
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(minHeight: 40)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        if waitingItems.count > Self.defaultVisibleWaiting {
                            showMoreToggle(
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
    private var completedSection: some View {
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
                    }
                    .buttonStyle(.plain)
                    .disabled(isArchivingDone)

                    sectionCollapseButton(collapsed: $collapsedCompleted)
                }

                if !collapsedCompleted {
                    let avatars = avatarAssignments
                    let visible = showAllCompleted
                        ? completedWorkers
                        : Array(completedWorkers.prefix(Self.defaultVisibleWorkers))
                    VStack(spacing: 2) {
                        ForEach(visible, id: \.self) { worker in
                            briefingWorkerRow(worker, avatar: avatars[worker.agentId])
                        }
                        if completedWorkers.count > Self.defaultVisibleWorkers {
                            showMoreToggle(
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

                    sectionCollapseButton(collapsed: $collapsedHandled)
                }

                if !collapsedHandled {
                    let visible = showAllActivity
                        ? activityEntries
                        : Array(activityEntries.prefix(Self.defaultVisibleActivity))
                    VStack(spacing: 4) {
                        ForEach(visible, id: \.self) { entry in
                            let entryKey = "\(entry.seq):\(entry.timestampMs)"
                            let isExpanded = expandedActivityKeys.contains(entryKey)
                            let isDenied = entry.decision.lowercased() == "deny"

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: isDenied ? "xmark" : "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(isDenied ? palette.danger : palette.direct)
                                        .padding(.top, 3)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(entry.agentTitle)
                                                .font(OrbitTypography.subhead(.medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)

                                            Spacer(minLength: 4)

                                            Text(OrbitFormatters.briefingElapsedLabel(timestampMs: entry.timestampMs))
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgFaint)
                                                .fixedSize()
                                        }

                                        Text(entry.summary)
                                            .font(OrbitTypography.meta(.regular))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)

                                        HStack(spacing: 4) {
                                            Text(isDenied ? OrbitL10n.tr("Denied") : OrbitL10n.tr("Allowed"))
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(isDenied ? palette.danger : palette.direct)
                                            Text("·")
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgFaint)
                                            Text(actorDisplayLabel(entry.actor))
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }

                                    if let targetAgentId = entry.agentId, !targetAgentId.isEmpty {
                                        Button {
                                            let targetHost = (entry.hostId?.isEmpty == false ? entry.hostId : nil)
                                                ?? primaryRouterHostId
                                                ?? store.selectedHostId
                                                ?? ""
                                            if !targetHost.isEmpty {
                                                openSession(hostId: targetHost, agentId: targetAgentId)
                                            }
                                        } label: {
                                            Image(systemName: "arrow.up.right")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(palette.fgMuted)
                                                .frame(width: 24, height: 24)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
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
                                }

                                if isExpanded && !entry.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(entry.reason.trimmingCharacters(in: .whitespacesAndNewlines))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.leading, 16)
                                        .transition(.orbitDisclosure(reduceMotion: reduceMotion))
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                isExpanded ? palette.recessed : Color.clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                        }

                        if activityEntries.count > Self.defaultVisibleActivity {
                            showMoreToggle(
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

                    sectionCollapseButton(collapsed: $collapsedHosts)
                }

                if !collapsedHosts {
                    OrbitFlowLayout(spacing: 6, rowSpacing: 6, alignment: .leading) {
                        ForEach(hostItems, id: \.hostId) { host in
                            Button {
                                OrbitHaptics.trigger(.selection)
                                store.selectHost(host.hostId)
                                if dismissOnNavigate { onClose() }
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(host.online ? palette.direct : palette.fgMuted)
                                        .frame(width: 6, height: 6)
                                    Text(
                                        OrbitFormatters.compactHostLabel(
                                            hostId: host.hostId,
                                            displayName: host.name,
                                            in: store.hosts
                                        )
                                    )
                                        .font(OrbitTypography.meta(host.isPersonalAgentHost ? .medium : .regular))
                                        .foregroundStyle(host.isPersonalAgentHost ? palette.fgPrimary : palette.fgSecondary)
                                        .lineLimit(1)
                                    if host.isPersonalAgentHost {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    host.isPersonalAgentHost ? palette.recessed : palette.elevated,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Shared Row & Helper Builders

    private func briefingWorkerRow(
        _ worker: FfiBriefingWorker,
        avatar: OrbitSubagentAvatarAsset?
    ) -> some View {
        let liveAgent = resolveLiveAgent(hostId: worker.hostId, agentId: worker.agentId)
        let catalogs = store.detail(forHostId: worker.hostId)?.providerCatalogs ?? []
        let modelLabel = OrbitFormatters.compactAgentModelLabel(agent: liveAgent, catalogs: catalogs)
        let effortLabel = liveAgent?.effort.map(OrbitFormatters.compactEffortLabel)
        let dotColor: Color? = {
            switch worker.state {
            case .awaiting: return palette.warning
            case .error: return palette.danger
            case .running: return palette.direct
            case .done, .idle: return nil
            }
        }()
        let statusInfo: (String, Color, Bool) = {
            switch worker.state {
            case .running: return (OrbitL10n.tr("Working"), palette.fgMuted, false)
            case .awaiting: return (OrbitL10n.tr("Approval required"), palette.warning, true)
            case .error: return (OrbitL10n.tr("Failed"), palette.danger, true)
            case .done: return (OrbitL10n.tr("Finished"), palette.fgMuted, false)
            case .idle: return (OrbitL10n.tr("Idle"), palette.fgMuted, false)
            }
        }()
        let isSelected = !store.isDraftNewSession
            && store.selectedHostId == worker.hostId
            && store.selectedAgentId == worker.agentId

        return Button {
            openSession(hostId: worker.hostId, agentId: worker.agentId)
        } label: {
            HStack(spacing: OrbitSpacing.sm) {
                CachedSubagentAvatarView(
                    seed: worker.agentId,
                    size: 24,
                    assetOverride: avatar,
                    statusDotColor: dotColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(worker.title.isEmpty ? worker.agentId : worker.title)
                            .font(OrbitTypography.rowTitle(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        let elapsed = OrbitFormatters.briefingElapsedLabel(timestampMs: worker.updatedAtMs)
                        if !elapsed.isEmpty {
                            Text(elapsed)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgFaint)
                                .fixedSize()
                        }
                    }

                    OrbitAgentMetaLineView(
                        provider: liveAgent?.provider ?? worker.provider,
                        modelLabel: modelLabel,
                        effortLabel: effortLabel,
                        fallbackLabel: liveAgent.map(OrbitFormatters.agentFallbackProviderLabel)
                            ?? OrbitFormatters.providerShortLabel(worker.provider),
                        statusText: statusInfo.0,
                        statusColor: statusInfo.1,
                        statusEmphasis: statusInfo.2,
                        secondaryMeta: hostItems.count > 1
                            ? OrbitFormatters.compactHostLabel(
                                hostId: worker.hostId,
                                displayName: worker.hostName,
                                in: store.hosts
                            )
                            : nil
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionCollapseButton(collapsed: Binding<Bool>) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                collapsed.wrappedValue.toggle()
            }
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .rotationEffect(.degrees(collapsed.wrappedValue ? 0 : 90))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func showMoreToggle(expanded: Binding<Bool>, hiddenCount: Int) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                expanded.wrappedValue.toggle()
            }
        } label: {
            Text(
                expanded.wrappedValue
                    ? OrbitL10n.tr("Show less")
                    : OrbitL10n.fmt("Show %d more…", hiddenCount)
            )
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 8)
            .frame(height: 28, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func waitIconName(_ kind: FfiBriefingWaitKind) -> String {
        switch kind {
        case .timer: return "alarm"
        case .goal: return "target"
        case .background: return "clock"
        }
    }

    private func waitIconColor(_ kind: FfiBriefingWaitKind) -> Color {
        switch kind {
        case .goal: return palette.direct
        case .timer: return palette.accentSky
        case .background: return palette.fgMuted
        }
    }

    private func actorDisplayLabel(_ actor: String) -> String {
        switch actor {
        case "personal_agent": return OrbitL10n.tr("Personal Agent")
        case "guardian_tier1": return OrbitL10n.tr("Guardian")
        default: return OrbitL10n.tr("Rule")
        }
    }

    private func resolveLiveAgent(hostId: String, agentId: String) -> FfiAgentCard? {
        store.detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })
    }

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
        let selectedWasArchived = targets.contains {
            $0.hostId == store.selectedHostId && $0.agentId == store.selectedAgentId
        }

        Task { @MainActor in
            defer { isArchivingDone = false }
            await Task.detached(priority: .userInitiated) {
                for pair in pairs {
                    coreRef.archiveAgent(hostId: pair.hostId, agentId: pair.agentId)
                }
            }.value
            guard !Task.isCancelled else { return }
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
