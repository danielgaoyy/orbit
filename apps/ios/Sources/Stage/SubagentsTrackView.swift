import SwiftUI

func hasProviderSubagentTurnContent(_ turns: [FfiStageTurn]) -> Bool {
    turns.contains { turn in
        !turn.liveSegments.isEmpty
            || !turn.foldedSteps.isEmpty
            || turn.terminalReply != nil
            || turn.agentMessage != nil
            || !turn.notices.isEmpty
            || !turn.compactions.isEmpty
            || !turn.turnDiffs.isEmpty
    }
}

func isProjectedProviderSubagentPromptOnly(
    _ turns: [FfiStageTurn],
    providerSubagentId: String
) -> Bool {
    guard turns.count == 1 else { return false }
    let hasContent = hasProviderSubagentTurnContent(turns)
    let promptInfo: (UInt64, String)? = {
        guard case let .userPrompt(seq, messageId, _, _, _, _, _, _, _)? = turns[0].userPrompt else {
            return nil
        }
        return (seq, messageId)
    }()
    return OrbitSubagentDisplayLogic.isProjectedProviderPromptOnly(
        turnCount: turns.count,
        hasContent: hasContent,
        promptSeq: promptInfo?.0,
        promptMessageId: promptInfo?.1,
        providerSubagentId: providerSubagentId
    )
}

func compactRemoteHostLabel(
    childHostId: String?,
    parentHostId: String?,
    hosts: [FfiHostCard]
) -> String? {
    let cleanChild = childHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cleanParent = parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !cleanChild.isEmpty, !cleanParent.isEmpty, cleanChild != cleanParent else { return nil }
    if let host = hosts.first(where: { $0.hostId == cleanChild }) {
        return OrbitFormatters.compactHostLabel(for: host, in: hosts)
    }
    return OrbitFormatters.compactHostLabel(hostId: cleanChild, displayName: "", in: hosts)
}

struct SubagentLineageStep: Identifiable, Equatable {
    let hostId: String
    let agentId: String
    let title: String

    var id: String { "\(hostId)::\(agentId)" }
}

struct SubagentPillPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.68 : 1.0)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.97 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

enum ScopedSubagentDecisionEntry: Identifiable {
    case permission(FfiTimelineItem)
    case question(FfiTimelineItem)
    case planApproval(FfiPendingPlanApproval)

    var id: String {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item { return "perm::\(rid)" }
            return "perm::\(seq)"
        case let .question(item):
            if case let .questionRequest(_, rid, _, _, _) = item { return "q::\(rid)" }
            return "q::\(seq)"
        case let .planApproval(plan):
            return "plan::\(plan.requestId)"
        }
    }

    var requestId: String? {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item { return rid }
            return nil
        case let .question(item):
            if case let .questionRequest(_, rid, _, _, _) = item { return rid }
            return nil
        case let .planApproval(plan):
            return plan.requestId
        }
    }

    var seq: UInt64 {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _) = item { return seq }
            return 0
        case let .question(item):
            if case let .questionRequest(seq, _, _, _, _) = item { return seq }
            return 0
        case let .planApproval(plan):
            return plan.seq
        }
    }
}

/// Approval banner surfaced whenever managed subagents are waiting for permission.
struct SubagentApprovalBanner: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let pendingChildren = store.isDraftNewSession ? [] : store.activePendingSubagentApprovals
        if !pendingChildren.isEmpty {
            let childAvatars = OrbitSubagentAvatarRoster.assign(seeds: pendingChildren.map(\.agentId))
            let hostIdByChildId = Dictionary(
                store.activeManagedSubagentsWithHost.map { ($0.agent.agentId, $0.hostId) },
                uniquingKeysWith: { first, _ in first }
            )
            let parentHostId = store.selectedHostId
            let hosts = store.hosts
            VStack(spacing: 6) {
                ForEach(pendingChildren, id: \.agentId) { child in
                    let childHostId = hostIdByChildId[child.agentId] ?? parentHostId ?? ""
                    let displayTitle = child.title.isEmpty
                        ? OrbitL10n.tr("Subagent awaiting approval")
                        : child.title
                    let remoteHost = compactRemoteHostLabel(
                        childHostId: childHostId,
                        parentHostId: parentHostId,
                        hosts: hosts
                    )
                    HStack(spacing: OrbitSpacing.xs) {
                        CachedSubagentAvatarView(
                            seed: child.agentId,
                            size: 28,
                            assetOverride: childAvatars[child.agentId],
                            statusDotColor: palette.warning
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(displayTitle)
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            HStack(spacing: 4) {
                                Text(OrbitL10n.fmt("%@ · Needs permission", child.providerLabel))
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(palette.warning)
                                    .lineLimit(1)
                                if let remoteHost {
                                    Text("·")
                                        .font(.system(size: 11, weight: .regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .accessibilityHidden(true)
                                    Text(remoteHost)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .padding(.leading, 4)
                        .accessibilityElement(children: .combine)

                        Spacer(minLength: 4)

                        Button {
                            guard !childHostId.isEmpty else { return }
                            store.hapticLight()
                            store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                                hostId: childHostId,
                                parentHostId: parentHostId,
                                parentAgentId: store.selectedAgentId ?? "",
                                childAgentId: child.agentId,
                                title: child.title.isEmpty ? OrbitL10n.tr("Subagent") : child.title
                            )
                        } label: {
                            Text(OrbitL10n.tr("Inspect"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 28)
                                .background(palette.subtleFill, in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(SubagentPillPressStyle())
                        .accessibilityLabel(OrbitL10n.tr("Inspect"))
                        .accessibilityHint(displayTitle)

                        Button {
                            guard !childHostId.isEmpty else { return }
                            store.hapticLight()
                            store.selectAgent(hostId: childHostId, agentId: child.agentId)
                        } label: {
                            Text(OrbitL10n.tr("Open"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 28)
                                .background(palette.warning.opacity(0.14), in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(SubagentPillPressStyle())
                        .accessibilityLabel(OrbitL10n.tr("Open"))
                        .accessibilityHint(displayTitle)
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.sm)
                    .padding(.vertical, 4)
                    .background(palette.warning.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.warning.opacity(0.35), lineWidth: 0.5)
                    )
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, 4)
        }
    }
}

/// Floating Liquid Glass Subagents pill docked above the composer + detail sheet
/// for both Orbit Managed Subagents and Provider Native Subagents.
struct SubagentsTrackPill: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let isDraft = store.isDraftNewSession
        let managed = isDraft ? [] : store.visibleManagedSubagents
        let native = isDraft ? [] : store.visibleProviderSubagents
        let totalCount = managed.count + native.count

        if totalCount > 0 {
            let parentInFlight = store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
            let awaitingCount = managed.reduce(0) { $0 + ($1.isAwaitingPermission ? 1 : 0) }
            let runningCount = managed.reduce(0) { $0 + ($1.isSessionInFlight && !$1.isAwaitingPermission ? 1 : 0) }
                + (parentInFlight ? native.reduce(0) { $0 + ($1.status == .running ? 1 : 0) } : 0)

            HStack {
                Button {
                    store.hapticLight()
                    store.presentSheetSafely(.subagentsList)
                } label: {
                    HStack(spacing: 6) {
                        if awaitingCount > 0 {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        } else if runningCount > 0 {
                            OrbitSpinnerRingView(color: palette.primary, size: 12)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .accessibilityHidden(true)
                        }

                        Text(OrbitL10n.fmt("Subagents · %d", totalCount))
                            .font(OrbitTypography.meta(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgPrimary)

                        if awaitingCount > 0 {
                            Text(OrbitL10n.fmt("%d waiting", awaitingCount))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(palette.warning)
                        } else if runningCount > 0 {
                            Text(OrbitL10n.fmt("%d running", runningCount))
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgSecondary)
                        }

                        Image(systemName: "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .orbitGlassSurface(
                        in: Capsule(),
                        tint: awaitingCount > 0 ? palette.warning.opacity(0.08) : nil,
                        interactive: true,
                        fallbackFill: palette.elevated,
                        fallbackBorder: awaitingCount > 0 ? palette.warning.opacity(0.45) : palette.hairline,
                        fallbackShadowOpacity: 0.08
                    )
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)

                Spacer()
            }
            .padding(.horizontal, OrbitSpacing.lg)
        }
    }
}

struct SubagentsListSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    private func buildAvatarAssignments(
        managed: [FfiAgentCard],
        native: [FfiProviderSubagentDescriptor]
    ) -> [String: OrbitSubagentAvatarAsset] {
        var resolved = OrbitSubagentAvatarRoster.assign(
            seeds: managed.map(\.agentId) + native.map(\.subagentId)
        )
        for entry in store.agentStage?.insights.subagents ?? [] {
            guard let asset = OrbitSubagentAvatarRoster.asset(forSlug: entry.avatarSlug) else {
                continue
            }
            if let childId = entry.childAgentId, !childId.isEmpty {
                resolved[childId] = asset
            }
            if let nativeId = entry.providerSubagentId, !nativeId.isEmpty {
                resolved[nativeId] = asset
            }
            if !entry.id.isEmpty {
                resolved[entry.id] = asset
            }
        }
        return resolved
    }

    var body: some View {
        let managed = store.visibleManagedSubagents
        let native = store.visibleProviderSubagents
        let parentInFlight = store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
        let hasFinished = managed.contains { !$0.isSessionInFlight && !$0.isAwaitingPermission }
            || native.contains { !(parentInFlight && $0.status == .running) }
        let avatars: [String: OrbitSubagentAvatarAsset] = (managed.isEmpty && native.isEmpty)
            ? [:]
            : buildAvatarAssignments(managed: managed, native: native)
        let hostIdByChildId: [String: String] = managed.isEmpty
            ? [:]
            : Dictionary(
                store.activeManagedSubagentsWithHost.map { ($0.agent.agentId, $0.hostId) },
                uniquingKeysWith: { first, _ in first }
            )
        let parentHostId = store.selectedHostId
        let hosts = store.hosts

        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    if managed.isEmpty && native.isEmpty {
                        if #available(iOS 17.0, *) {
                            ContentUnavailableView(
                                OrbitL10n.tr("No active subagents"),
                                systemImage: "arrow.triangle.branch"
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        } else {
                            VStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 24, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("No active subagents"))
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        }
                    } else {
                        if !managed.isEmpty {
                            sectionBlock(title: OrbitL10n.fmt("Orbit Managed Subagents (%d)", managed.count)) {
                                ForEach(managed, id: \.agentId) { child in
                                    let childHostId = hostIdByChildId[child.agentId] ?? parentHostId
                                    let remoteHost = compactRemoteHostLabel(
                                        childHostId: childHostId,
                                        parentHostId: parentHostId,
                                        hosts: hosts
                                    )
                                    managedSubagentCard(
                                        child,
                                        avatar: avatars[child.agentId],
                                        childHostId: childHostId,
                                        parentHostId: parentHostId,
                                        remoteHost: remoteHost
                                    )
                                }
                            }
                        }

                        if !native.isEmpty {
                            sectionBlock(title: OrbitL10n.fmt("Provider Native Subagents (%d)", native.count)) {
                                ForEach(native, id: \.subagentId) { sub in
                                    nativeSubagentCard(
                                        sub,
                                        avatar: avatars[sub.subagentId],
                                        parentInFlight: parentInFlight
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .orbitSoftScrollEdgeEffect()
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Subagents"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if hasFinished {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(OrbitL10n.tr("Archive Finished")) {
                            store.hapticLight()
                            store.archiveFinishedSubagents()
                        }
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
        }
    }

    private func sectionBlock<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)

            LazyVStack(spacing: OrbitSpacing.sm) {
                content()
            }
        }
    }

    private func managedSubagentCard(
        _ child: FfiAgentCard,
        avatar: OrbitSubagentAvatarAsset?,
        childHostId: String?,
        parentHostId: String?,
        remoteHost: String?
    ) -> some View {
        let dotColor: Color? = {
            if child.isAwaitingPermission { return palette.warning }
            if child.isSessionInFlight { return palette.direct }
            return nil
        }()
        let displayTitle = child.title.isEmpty ? OrbitL10n.tr("Subagent") : child.title
        let statusText = child.statusLabel.isEmpty
            ? (child.isAwaitingPermission
                ? OrbitL10n.tr("Needs permission")
                : (child.isSessionInFlight ? OrbitL10n.tr("Running") : OrbitL10n.tr("Idle")))
            : OrbitFormatters.localizedStatusLabel(child.statusLabel)

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: OrbitSpacing.xs) {
                CachedSubagentAvatarView(
                    seed: child.agentId,
                    size: 28,
                    assetOverride: avatar,
                    statusDotColor: dotColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        Text("\(child.providerLabel) · \(statusText)")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(child.isAwaitingPermission ? palette.warning : palette.fgMuted)
                            .lineLimit(1)

                        if let remoteHost {
                            Text("·")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(remoteHost)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(.leading, 4)
                .accessibilityElement(children: .combine)

                Spacer(minLength: 4)

                Button {
                    let resolvedHost = childHostId ?? ""
                    guard !resolvedHost.isEmpty else { return }
                    store.hapticLight()
                    if store.canShowInlineDiffInspector {
                        dismiss()
                    }
                    store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                        hostId: resolvedHost,
                        parentHostId: parentHostId,
                        parentAgentId: store.selectedAgentId ?? "",
                        childAgentId: child.agentId,
                        title: displayTitle
                    )
                } label: {
                    Text(OrbitL10n.tr("Inspect"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Inspect"))
                .accessibilityHint(displayTitle)

                Button {
                    let resolvedHost = childHostId ?? ""
                    guard !resolvedHost.isEmpty else { return }
                    store.hapticLight()
                    dismiss()
                    store.selectAgent(hostId: resolvedHost, agentId: child.agentId)
                } label: {
                    Text(OrbitL10n.tr("Open"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Open"))
                .accessibilityHint(displayTitle)
            }

            HStack(spacing: OrbitSpacing.md) {
                if child.isForegroundRunning || child.isAwaitingPermission {
                    Button {
                        store.hapticLight()
                        store.interruptAgent(agentId: child.agentId, hostId: childHostId)
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubagentPillPressStyle())
                    .accessibilityHint(displayTitle)
                }

                Button {
                    store.hapticLight()
                    store.detachAgent(child.agentId, hostId: childHostId)
                } label: {
                    Label(OrbitL10n.tr("Detach"), systemImage: "arrow.up.right.square")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityHint(displayTitle)

                Spacer()

                Button {
                    store.hapticLight()
                    store.archiveManagedSubagent(
                        child.agentId,
                        childHostId: childHostId,
                        parentHostId: store.selectedHostId
                    )
                } label: {
                    Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.danger)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityHint(displayTitle)
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.xs)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(child.isAwaitingPermission ? palette.warning.opacity(0.4) : palette.hairline, lineWidth: 0.5)
        )
    }

    private func nativeSubagentCard(
        _ sub: FfiProviderSubagentDescriptor,
        avatar: OrbitSubagentAvatarAsset?,
        parentInFlight: Bool
    ) -> some View {
        let nativeDotColor: Color? = {
            switch sub.status {
            case .running: return parentInFlight ? palette.direct : nil
            case .completed: return palette.direct
            case .failed: return palette.danger
            case .canceled: return nil
            }
        }()
        let nativeStatusLabel: String = {
            switch sub.status {
            case .running: return parentInFlight ? OrbitL10n.tr("Running") : OrbitL10n.tr("Completed")
            case .completed: return OrbitL10n.tr("Completed")
            case .failed: return OrbitL10n.tr("Failed")
            case .canceled: return OrbitL10n.tr("Canceled")
            }
        }()
        let displayTitle = sub.title.isEmpty ? sub.subagentId : sub.title

        let openInspector: () -> Void = {
            store.hapticLight()
            guard let hostId = store.selectedHostId, !hostId.isEmpty else { return }
            if store.canShowInlineDiffInspector {
                dismiss()
            }
            store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                hostId: hostId,
                parentHostId: hostId,
                parentAgentId: sub.parentAgentId,
                providerSubagentId: sub.subagentId,
                title: displayTitle,
                fallbackPrompt: OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(sub.subtitle)
            )
        }

        return HStack(spacing: OrbitSpacing.xs) {
            Button(action: openInspector) {
                HStack(spacing: OrbitSpacing.sm) {
                    CachedSubagentAvatarView(
                        seed: sub.subagentId,
                        size: 28,
                        assetOverride: avatar,
                        statusDotColor: nativeDotColor
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayTitle)
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if let subtitle = sub.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(SubagentPillPressStyle())
            .accessibilityElement(children: .combine)
            .accessibilityValue(nativeStatusLabel)

            Button(action: openInspector) {
                Text(OrbitL10n.tr("Inspect"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .background(palette.subtleFill, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(SubagentPillPressStyle())
            .accessibilityLabel(OrbitL10n.tr("Inspect"))
            .accessibilityHint(displayTitle)

            if parentInFlight && sub.status == .running {
                Button {
                    store.hapticLight()
                    store.interruptActiveAgent()
                } label: {
                    Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .background(palette.warning.opacity(0.12), in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Stop Running Subagent"))
                .accessibilityHint(displayTitle)
            } else {
                Button {
                    store.hapticLight()
                    store.archiveNativeSubagent(sub.subagentId)
                } label: {
                    Image(systemName: "archivebox")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Archive Native Subagent"))
                .accessibilityHint(displayTitle)
            }
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, OrbitSpacing.sm)
        .padding(.vertical, OrbitSpacing.sm)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}

/// Dedicated steer composer bar isolated from `StageScopedConversationView` so typing never
/// re-flattens conversation rows or invalidates the scroll viewport.
struct SubagentSteerComposerBar: View {
    @ObservedObject var store: OrbitIosStore
    let targetId: String
    let hostId: String
    let childId: String
    let isForegroundRunning: Bool
    @Binding var pendingQuoteText: String?
    let onSubmitted: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var steerText: String = ""
    @State private var isSending: Bool = false
    @State private var activeTargetId: String = ""
    @State private var submitTask: Task<Void, Never>? = nil

    var body: some View {
        let trimmed = steerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = !trimmed.isEmpty && !isSending
        HStack(alignment: .bottom, spacing: OrbitSpacing.xs) {
            TextField(OrbitL10n.tr("Message or steer subagent…"), text: $steerText, axis: .vertical)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1...4)
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.vertical, 4)

            Button {
                submit()
            } label: {
                Text(OrbitL10n.tr("Send"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(canSend ? palette.onPrimary : palette.fgMuted)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 36)
                    .background(
                        canSend ? palette.primary : palette.subtleFill,
                        in: Capsule()
                    )
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(SubagentPillPressStyle())
            .disabled(!canSend)
            .accessibilityLabel(OrbitL10n.tr("Send"))
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, 4)
        .background(palette.canvas)
        .onAppear {
            activeTargetId = targetId
        }
        .onDisappear {
            submitTask?.cancel()
            submitTask = nil
            isSending = false
        }
        .onChange(of: targetId) { _, nextTargetId in
            submitTask?.cancel()
            submitTask = nil
            activeTargetId = nextTargetId
            steerText = ""
            isSending = false
        }
        .onChange(of: pendingQuoteText) { _, nextQuote in
            guard let quote = nextQuote?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty else {
                return
            }
            let formatted = quote.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n")
            if steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                steerText = formatted + "\n\n"
            } else {
                steerText += "\n" + formatted + "\n"
            }
            pendingQuoteText = nil
        }
    }

    @MainActor
    private func submit() {
        let clean = steerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isSending else { return }
        let submittedTargetId = targetId
        let submittedHostId = hostId
        let submittedChildId = childId
        let behavior: FfiActiveTurnBehavior = isForegroundRunning ? .steer : .queue
        activeTargetId = submittedTargetId
        isSending = true
        steerText = ""
        store.hapticLight()
        submitTask?.cancel()
        submitTask = Task { @MainActor in
            let outcome = await store.sendPromptWithBehavior(
                hostId: submittedHostId,
                agentId: submittedChildId,
                prompt: clean,
                behavior: behavior
            )
            guard !Task.isCancelled, activeTargetId == submittedTargetId else { return }
            submitTask = nil
            isSending = false
            if let err = outcome.errorMessage, !err.isEmpty {
                if steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    steerText = clean
                }
                store.showToast(OrbitErrorFormatter.humanize(err))
            } else if outcome.isStale {
                if steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    steerText = clean
                }
            } else {
                onSubmitted()
            }
        }
    }
}
