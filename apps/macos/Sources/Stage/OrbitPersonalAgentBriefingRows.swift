import AppKit
import Observation
import SwiftUI

// MARK: - Briefing Sub-Row Views & Waiting List

struct OrbitBriefingActiveMonitorEntry: Identifiable {
    var id: String { key }
    let key: String
    let hostId: String
    let monitor: FfiMonitorWatchRecord
}

struct OrbitBriefingWaitingListView: View {
    @Bindable var store: OrbitMacAppStore
    let waitingItems: [FfiBriefingWaitItem]
    let activeMonitors: [OrbitBriefingActiveMonitorEntry]
    let nowMs: Int64
    let palette: OrbitPalette
    let onStopMonitor: (String, String) async -> Void

    var body: some View {
        VStack(spacing: 5) {
            ForEach(waitingItems, id: \.key) { item in
                let liveTimer = resolveLiveTimer(for: item)
                let liveGoal = resolveLiveGoal(for: item)

                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: waitIconName(for: item.kind))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(item.kind == .timer ? palette.accentSky : OrbitMacGlassVibrancy.secondaryLabel)
                        .frame(width: 14, height: 16)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(item.title.isEmpty ? item.agentId : item.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let dueAtMs = item.dueAtMs, dueAtMs > 0 {
                                let countdown = OrbitMacStageOverviewLogic.formatTimerCountdown(
                                    fireAtMs: UInt64(max(0, dueAtMs)),
                                    nowMs: nowMs
                                )
                                Text(countdown)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.accentSky)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(palette.accentSky.opacity(0.12), in: Capsule())
                            }
                        }
                        if !item.detail.isEmpty {
                            Text(item.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                                .lineLimit(2)
                        }

                        // Quick inline controls for live timers or goals
                        if let liveTimer {
                            HStack(spacing: 6) {
                                miniActionButton(OrbitL10n.tr("overview.runTimerNow", defaultValue: "Run now"), icon: "play.fill") {
                                    Task { @MainActor in
                                        await store.fireConditionalTimerNow(
                                            hostId: item.hostId,
                                            timerId: liveTimer.timerId
                                        )
                                    }
                                }
                                miniActionButton(OrbitL10n.tr("Cancel"), icon: "xmark", tint: palette.danger) {
                                    Task { @MainActor in
                                        await store.cancelConditionalTimer(
                                            hostId: item.hostId,
                                            timerId: liveTimer.timerId
                                        )
                                    }
                                }
                            }
                            .padding(.top, 2)
                        } else if let liveGoal {
                            let isPaused = liveGoal.status == .paused
                            HStack(spacing: 6) {
                                miniActionButton(
                                    isPaused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause"),
                                    icon: isPaused ? "play.fill" : "pause.fill"
                                ) {
                                    Task { @MainActor in
                                        await store.controlGoalRun(
                                            hostId: item.hostId,
                                            goalId: liveGoal.goalId,
                                            action: isPaused ? .resume : .pause
                                        )
                                    }
                                }
                                if !item.agentId.isEmpty {
                                    miniActionButton(OrbitL10n.tr("Open"), icon: "arrow.up.right") {
                                        store.selectSession(hostId: item.hostId, agentId: item.agentId)
                                    }
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(OrbitMacGlassVibrancy.subtlePillFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(OrbitMacGlassVibrancy.subtleBorder, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
                .orbitPointingHandCursor(!item.agentId.isEmpty)
                .onTapGesture {
                    if !item.agentId.isEmpty {
                        store.selectSession(hostId: item.hostId, agentId: item.agentId)
                    }
                }
            }

            ForEach(activeMonitors) { entry in
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.direct)
                        .frame(width: 14, height: 16)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.monitor.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                            .lineLimit(1)
                        Text(OrbitBriefingBridgeHelpers.monitorKindLabel(entry.monitor.kind))
                            .font(.system(size: 11))
                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            miniActionButton(OrbitL10n.tr("Stop"), icon: "stop.fill", tint: palette.danger) {
                                Task { @MainActor in
                                    await onStopMonitor(entry.hostId, entry.monitor.monitorId)
                                }
                            }
                            if !entry.monitor.agentId.isEmpty {
                                miniActionButton(OrbitL10n.tr("Open"), icon: "arrow.up.right") {
                                    store.selectSession(hostId: entry.hostId, agentId: entry.monitor.agentId)
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(OrbitMacGlassVibrancy.subtlePillFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(OrbitMacGlassVibrancy.subtleBorder, lineWidth: 0.5)
                )
            }
        }
    }

    @ViewBuilder
    private func miniActionButton(
        _ title: String,
        icon: String,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(tint ?? OrbitMacGlassVibrancy.secondaryLabel)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3)
            .background(OrbitMacGlassVibrancy.hoverFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(OrbitMacGlassVibrancy.subtleBorder, lineWidth: 0.5)
            )
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
    }

    private func waitIconName(for kind: FfiBriefingWaitKind) -> String {
        switch kind {
        case .timer: return "alarm"
        case .goal: return "target"
        case .background: return "hourglass"
        }
    }

    private func resolveLiveTimer(for item: FfiBriefingWaitItem) -> FfiConditionalTimerRecord? {
        guard item.kind == .timer,
              let detail = store.fleet.hostDetailsById[item.hostId]
        else {
            return nil
        }
        return detail.conditionalTimers.first {
            "timer:\(item.hostId):\($0.timerId)" == item.key && $0.state == .armed
        } ?? detail.conditionalTimers.first {
            $0.agentId == item.agentId && $0.state == .armed
        }
    }

    private func resolveLiveGoal(for item: FfiBriefingWaitItem) -> FfiGoalRunRecord? {
        guard item.kind == .goal,
              let detail = store.fleet.hostDetailsById[item.hostId]
        else {
            return nil
        }
        return detail.goalRuns.first {
            "goal:\(item.hostId):\($0.goalId)" == item.key
                && ($0.status == .running || $0.status == .verifying || $0.status == .paused)
        } ?? detail.goalRuns.first {
            $0.agentId == item.agentId
                && ($0.status == .running || $0.status == .verifying || $0.status == .paused)
        }
    }
}

struct OrbitBriefingDecisionCard: View {
    let decision: FfiBriefingDecision
    let avatarAsset: OrbitSubagentAvatarAsset?
    let palette: OrbitPalette
    let onApprove: (String) -> Void
    let onDeny: (String) -> Void
    let onOpen: () -> Void

    var body: some View {
        let isPlan = decision.kind == .plan
        let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
            permissionRequestId: decision.requestId,
            isPlanApproval: isPlan,
            humanOnly: decision.humanOnly,
            riskLevelString: decision.riskLevel
        )
        let canInlineApproveDeny: Bool = {
            guard decision.kind == .permission,
                  case .inlineApproveDeny = policy
            else {
                return false
            }
            return true
        }()
        let riskLower = (decision.riskLevel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isHighRisk = riskLower == "high" || riskLower == "critical"
        let elapsed = OrbitPersonalAgentBriefingModel.formatBriefingElapsed(
            timestampMs: decision.updatedAtMs,
            nowMs: Int64(Date().timeIntervalSince1970 * 1_000)
        )

        VStack(alignment: .leading, spacing: 6) {
            // Top Header
            HStack(alignment: .center, spacing: 7) {
                OrbitSubagentAvatarView(
                    seed: decision.agentId,
                    size: 20,
                    assetOverride: avatarAsset,
                    status: decision.kind == .error ? .failed : .awaitingPermission,
                    showStatusBadge: decision.kind == .error
                )
                Text(decision.agentTitle.isEmpty ? decision.agentId : decision.agentTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !elapsed.isEmpty {
                    Text(elapsed)
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                }
            }

            // Summary
            if !decision.summary.isEmpty {
                Text(decision.summary)
                    .font(.system(size: 12))
                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Risk / Human-Only / Kind Chips
            HStack(spacing: 5) {
                Text(kindBadgeLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(OrbitMacGlassVibrancy.subtlePillFill, in: Capsule())

                if !riskLower.isEmpty {
                    let riskColor: Color = isHighRisk ? palette.danger : (riskLower == "medium" ? palette.warning : palette.direct)
                    Text(riskLower.capitalized)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(riskColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(riskColor.opacity(0.12), in: Capsule())
                }

                if decision.humanOnly {
                    Text(OrbitL10n.tr("Human Only"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.warning.opacity(0.12), in: Capsule())
                }
            }

            // PA Router Recommendation Badge
            if let rec = decision.routerRecommendation {
                let recAllow = rec.decision.lowercased().contains("allow")
                let recColor = recAllow ? palette.direct : palette.danger
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                            .font(.system(size: 10, weight: .semibold))
                        Text(
                            recAllow
                                ? OrbitL10n.tr("briefing.paRecommendAllow", defaultValue: "Personal Agent recommends: Allow")
                                : OrbitL10n.tr("briefing.paRecommendDeny", defaultValue: "Personal Agent recommends: Deny")
                        )
                        .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(recColor)

                    if !rec.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(rec.reason)
                            .font(.system(size: 11))
                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(recColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(recColor.opacity(0.24), lineWidth: 0.5)
                )
            }

            // Safety-Gated Action Row
            HStack(spacing: 6) {
                if canInlineApproveDeny, case let .inlineApproveDeny(allowToken, denyToken) = policy {
                    Button {
                        onApprove(allowToken)
                    } label: {
                        Text(OrbitL10n.tr("Allow"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 11)
                            .frame(height: 24)
                            .background(palette.primary, in: Capsule())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()

                    Button {
                        onDeny(denyToken)
                    } label: {
                        Text(OrbitL10n.tr("Deny"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(palette.danger.opacity(0.11), in: Capsule())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()

                    Spacer(minLength: 4)

                    OrbitOverviewIconButton(
                        symbol: "arrow.up.right.square",
                        tooltip: OrbitL10n.tr("briefing.openSession", defaultValue: "Open session"),
                        isCircular: true,
                        action: onOpen
                    )
                } else {
                    Button(action: onOpen) {
                        HStack(spacing: 4) {
                            Image(systemName: "eye")
                                .font(.system(size: 11, weight: .medium))
                            Text(OrbitL10n.tr("briefing.reviewAction", defaultValue: "Review"))
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        .frame(maxWidth: .infinity)
                        .frame(height: 25)
                        .background(OrbitMacGlassVibrancy.hoverFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(OrbitMacGlassVibrancy.subtleBorder, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                }
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(
            OrbitMacGlassVibrancy.elevatedSubcardFill(isDark: palette.isDark),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    (isHighRisk ? palette.danger : palette.warning).opacity(0.32),
                    lineWidth: 0.5
                )
        )
    }

    private var kindBadgeLabel: String {
        switch decision.kind {
        case .plan: return OrbitL10n.tr("briefing.planReviewBadge", defaultValue: "Plan review")
        case .permission: return OrbitL10n.tr("Permission")
        case .awaiting: return OrbitL10n.tr("Question")
        case .error: return OrbitL10n.tr("Error")
        }
    }
}

struct OrbitBriefingWorkerRow: View {
    let item: OrbitPartitionedBriefingWorker
    let avatarAsset: OrbitSubagentAvatarAsset?
    let provider: FfiProviderKind
    let model: String?
    let stepPreview: String
    let palette: OrbitPalette
    let reduceMotion: Bool
    let onOpen: () -> Void
    let onArchive: (() -> Void)?
    let onHarvest: (() -> Void)?

    @State private var isHovered: Bool = false

    private var avatarStatus: OrbitSubagentAvatarStatus {
        switch item.status {
        case .running: return .running
        case .awaitingPermission: return .awaitingPermission
        case .completed: return .completed
        case .failed: return .failed
        case .canceled: return .canceled
        case .idle: return .idle
        }
    }

    var body: some View {
        let indent = CGFloat(min(item.indentLevel, 2)) * 12
        let avatarSize: CGFloat = item.indentLevel > 0 ? 20 : 24
        let status = avatarStatus

        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                OrbitSubagentAvatarView(
                    seed: item.worker.agentId,
                    size: avatarSize,
                    assetOverride: avatarAsset,
                    status: status,
                    showStatusBadge: !status.isActive
                )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(item.worker.title.isEmpty ? item.worker.agentId : item.worker.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        OrbitProviderIcon(provider: provider, size: 11)
                        if let lineage = item.lineage, !lineage.isEmpty {
                            Text(lineage)
                                .font(.system(size: 11))
                                .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                                .lineLimit(1)
                        } else if !stepPreview.isEmpty {
                            Text(stepPreview)
                                .font(.system(size: 11))
                                .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                                .lineLimit(1)
                        } else if let model, !model.isEmpty {
                            Text(model)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 4)

                if onArchive != nil || onHarvest != nil {
                    HStack(spacing: 4) {
                        if let onHarvest {
                            Button(action: onHarvest) {
                                Image(systemName: "tray.and.arrow.down")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.direct)
                                    .frame(width: 22, height: 22)
                                    .background(palette.direct.opacity(0.11), in: Circle())
                            }
                            .buttonStyle(OrbitMacTactilePlainButtonStyle())
                            .orbitPointingHandCursor()
                            .help(OrbitL10n.tr("Harvest to Workspace Board & Archive"))
                        }
                        if let onArchive {
                            Button(action: onArchive) {
                                Image(systemName: "archivebox")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                                    .frame(width: 22, height: 22)
                                    .background(OrbitMacGlassVibrancy.subtlePillFill, in: Circle())
                            }
                            .buttonStyle(OrbitMacTactilePlainButtonStyle())
                            .orbitPointingHandCursor()
                            .help(OrbitL10n.tr("Archive"))
                        }
                    }
                }
            }
        }
        .padding(.leading, 8 + indent)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .orbitGlassRowSurface(isSelected: false, isHovered: isHovered, cornerRadius: 9)
        .orbitPointingHandCursor()
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .onTapGesture(perform: onOpen)
        .help(item.lineage ?? item.worker.title)
    }
}

struct OrbitBriefingActivityRow: View {
    let entry: FfiPersonalAgentActivityEntry
    let nowMs: Int64
    let isExpanded: Bool
    let palette: OrbitPalette
    let onToggleExpand: () -> Void
    let onOpenSession: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        let lowerDecision = entry.decision.lowercased()
        let decisionColor: Color = lowerDecision.contains("allow")
            ? palette.direct
            : (lowerDecision.contains("deny") ? palette.danger : OrbitMacGlassVibrancy.secondaryLabel)
        let elapsed = OrbitPersonalAgentBriefingModel.formatBriefingElapsed(
            timestampMs: entry.timestampMs,
            nowMs: nowMs
        )

        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggleExpand) {
                HStack(alignment: .center, spacing: 6) {
                    Text(entry.decision.capitalized)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(decisionColor)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(decisionColor.opacity(0.12), in: Capsule())

                    Text(entry.summary.isEmpty ? entry.agentTitle : entry.summary)
                        .font(.system(size: 12))
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if !elapsed.isEmpty {
                        Text(elapsed)
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor()

            OrbitMacCollapsibleRegion(isExpanded: isExpanded) {
                VStack(alignment: .leading, spacing: 4) {
                    if !entry.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(entry.reason)
                            .font(.system(size: 11))
                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Text(entry.agentTitle.isEmpty ? entry.actor : entry.agentTitle)
                            .font(.system(size: 11))
                            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                            .lineLimit(1)
                        Spacer()
                        if let aid = entry.agentId, !aid.isEmpty {
                            Button(OrbitL10n.tr("Open"), action: onOpenSession)
                                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                .orbitPointingHandCursor()
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(
            isHovered ? OrbitMacGlassVibrancy.hoverFill : OrbitMacGlassVibrancy.subtlePillFill,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }
}

struct OrbitBoundedCountdownSchedule: TimelineSchedule {
    let endDate: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        let interval: TimeInterval = (mode == .lowFrequency) ? 60.0 : 1.0
        return Entries(startDate: startDate, endDate: endDate, interval: interval)
    }

    struct Entries: Sequence, IteratorProtocol {
        private var nextDate: Date
        private let endDate: Date
        private let interval: TimeInterval
        private var finished: Bool = false

        init(startDate: Date, endDate: Date, interval: TimeInterval) {
            self.nextDate = startDate
            self.endDate = endDate
            self.interval = interval
        }

        mutating func next() -> Date? {
            guard !finished else { return nil }
            let current = nextDate
            if current >= endDate {
                finished = true
                return current
            }
            nextDate = Swift.min(endDate, current.addingTimeInterval(interval))
            return current
        }
    }
}
