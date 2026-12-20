import SwiftUI

// MARK: - Personal Agent Briefing Card & Row Subviews

struct BriefingDecisionCardView: View {
    @ObservedObject var store: OrbitIosStore
    let decision: FfiBriefingDecision
    let avatar: OrbitSubagentAvatarAsset?
    let showHostMeta: Bool
    let onOpenSession: (String, String) -> Void
    let onResolveDecision: (String, String) -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let isDanger = decision.kind == .error
            || decision.riskLevel?.lowercased() == "high"
            || decision.riskLevel?.lowercased() == "critical"
        let liveAgent = store.detail(forHostId: decision.hostId)?.agents.first(where: { $0.agentId == decision.agentId })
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

        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Button {
                onOpenSession(decision.hostId, decision.agentId)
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
                            secondaryMeta: showHostMeta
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

            HStack(spacing: 4) {
                Spacer(minLength: 0)

                if decision.kind == .permission, let reqId = decision.requestId, !reqId.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.warning)
                        onResolveDecision(reqId, "deny")
                    } label: {
                        Text(OrbitL10n.tr("Deny"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(palette.danger.opacity(0.12), in: Capsule())
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        OrbitHaptics.trigger(.success)
                        onResolveDecision(reqId, "allow")
                    } label: {
                        Text(OrbitL10n.tr("Allow"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(palette.primary, in: Capsule())
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    onOpenSession(decision.hostId, decision.agentId)
                } label: {
                    Text(decision.kind == .plan ? OrbitL10n.tr("Review") : OrbitL10n.tr("View"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(palette.subtleFill, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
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
}

struct BriefingWorkerRowView: View {
    @ObservedObject var store: OrbitIosStore
    let worker: FfiBriefingWorker
    let avatar: OrbitSubagentAvatarAsset?
    let showHostMeta: Bool
    let onOpenSession: (String, String) -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let liveAgent = store.detail(forHostId: worker.hostId)?.agents.first(where: { $0.agentId == worker.agentId })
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

        Button {
            onOpenSession(worker.hostId, worker.agentId)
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
                        secondaryMeta: showHostMeta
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
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct BriefingWaitRowView: View {
    let item: FfiBriefingWaitItem
    let onTap: () -> Void

    @Environment(\.orbitPalette) private var palette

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

    var body: some View {
        Button(action: onTap) {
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
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct BriefingActivityRowView: View {
    let entry: FfiPersonalAgentActivityEntry
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onOpenSession: (String) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func actorDisplayLabel(_ actor: String) -> String {
        switch actor {
        case "personal_agent": return OrbitL10n.tr("Personal Agent")
        case "guardian_tier1": return OrbitL10n.tr("Guardian")
        default: return OrbitL10n.tr("Rule")
        }
    }

    var body: some View {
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
                        onOpenSession(targetAgentId)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggleExpand)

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
}

struct BriefingHostChipView: View {
    let host: FfiBriefingHost
    let allHosts: [FfiHostCard]
    let onTap: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                Circle()
                    .fill(host.online ? palette.direct : palette.fgMuted)
                    .frame(width: 6, height: 6)
                Text(
                    OrbitFormatters.compactHostLabel(
                        hostId: host.hostId,
                        displayName: host.name,
                        in: allHosts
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
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct BriefingSectionCollapseButton: View {
    @Binding var collapsed: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                collapsed.toggle()
            }
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .rotationEffect(.degrees(collapsed ? 0 : 90))
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct BriefingShowMoreToggle: View {
    @Binding var expanded: Bool
    let hiddenCount: Int

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                expanded.toggle()
            }
        } label: {
            Text(
                expanded
                    ? OrbitL10n.tr("Show less")
                    : OrbitL10n.fmt("Show %d more…", hiddenCount)
            )
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 8)
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
