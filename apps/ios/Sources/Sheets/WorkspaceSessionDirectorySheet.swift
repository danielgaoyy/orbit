import SwiftUI

// MARK: - Canonical Shared Session Signal Glyph (Desktop `DirectorySignalGlyph` Parity)

struct OrbitSessionSignalGlyph: View {
    let signal: OrbitWorkspaceNavigationLogic.SessionSignalKind
    var isSelected: Bool = false
    var compact: Bool = false

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        switch signal {
        case .awaitingPermission:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                .foregroundStyle(palette.warning)
                .accessibilityHidden(true)
        case .error:
            Circle()
                .fill(palette.danger)
                .frame(width: compact ? 6 : 6.5, height: compact ? 6 : 6.5)
                .accessibilityHidden(true)
        case .manualUnread:
            Circle()
                .fill(palette.accentSky)
                .frame(width: compact ? 6 : 6.5, height: compact ? 6 : 6.5)
                .accessibilityHidden(true)
        case .running:
            OrbitSpinnerRingView(
                color: isSelected ? palette.fgPrimary : palette.fgSecondary,
                size: compact ? 10.5 : 11.5,
                lineWidth: 1.35
            )
        case .timer:
            Image(systemName: "alarm")
                .font(.system(size: compact ? 10 : 11, weight: .medium))
                .foregroundStyle(palette.fgMuted.opacity(0.85))
                .accessibilityHidden(true)
        case .unread:
            Circle()
                .fill(palette.accentSky)
                .frame(width: compact ? 6 : 6.5, height: compact ? 6 : 6.5)
                .accessibilityHidden(true)
        case .worktree:
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: compact ? 9.5 : 10.5, weight: .medium))
                .foregroundStyle(isSelected ? palette.fgSecondary : palette.fgMuted)
                .accessibilityHidden(true)
        case .idle:
            Circle()
                .fill(isSelected ? palette.fgSecondary : palette.fgFaint.opacity(0.75))
                .frame(width: compact ? 4.5 : 5, height: compact ? 4.5 : 5)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Shared Workspace Session Directory Sheet (Desktop `#182` / `#186` Parity)

struct WorkspaceSessionDirectorySheet: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let workspaceId: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var frozenAgentIds: [String] = []
    @State private var searchQuery: String = ""

    private var hostDetail: FfiHostDetail? {
        store.detail(forHostId: hostId)
    }

    private var workspace: FfiWorkspaceSummary? {
        hostDetail?.workspaces.first(where: { $0.workspaceId == workspaceId })
    }

    private var liveMembers: [FfiAgentCard] {
        store.workspaceMembers(hostId: hostId, workspaceId: workspaceId)
    }

    private var orderedMembers: [FfiAgentCard] {
        guard !frozenAgentIds.isEmpty else { return liveMembers }
        let byId = Dictionary(liveMembers.map { ($0.agentId, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered: [FfiAgentCard] = []
        ordered.reserveCapacity(liveMembers.count)
        var seen = Set<String>()
        for id in frozenAgentIds {
            if let ag = byId[id] {
                ordered.append(ag)
                seen.insert(id)
            }
        }
        for ag in liveMembers where !seen.contains(ag.agentId) {
            ordered.append(ag)
        }
        return ordered
    }

    private var showSearchBar: Bool {
        orderedMembers.count >= 4 || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredMembers: [FfiAgentCard] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return orderedMembers }
        return orderedMembers.filter { ag in
            let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: ag.title,
                handle: ag.handle,
                fallback: OrbitL10n.tr("New Conversation")
            )
            let haystack = [
                title,
                ag.taskSummary ?? "",
                ag.handle ?? "",
                ag.worktreeBranch ?? "",
                ag.statusLabel,
                OrbitFormatters.providerLabel(ag.provider),
            ]
            .joined(separator: " ")
            .lowercased()
            return haystack.contains(q)
        }
    }

    private var activeConflicts: [FfiWorkspaceEvent] {
        store.activeWorkspaceConflicts(for: workspaceId, hostId: hostId)
    }

    private var rootCwd: String {
        workspace?.projectRoot
            ?? workspace?.sourceCwd
            ?? workspace?.cwd
            ?? liveMembers.first?.cwd
            ?? (hostId == store.selectedHostId ? store.activeProjectRoot : "~")
    }

    private var siblingWorkspaces: [FfiWorkspaceSummary] {
        store.curatedWorkspaces(forHostId: hostId, rootCwd: rootCwd)
            .filter { $0.workspaceId != workspaceId }
    }

    private var remoteHostName: String? {
        guard store.hosts.count > 1,
              let host = store.hosts.first(where: { $0.hostId == hostId }),
              !host.isLocal else {
            return nil
        }
        return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
    }

    private var hasWorktreeHandoff: Bool {
        workspace?.isWorktree == true
            || liveMembers.contains(where: {
                $0.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            })
    }

    private var workspaceTitle: String {
        let raw = workspace?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? OrbitL10n.tr("Workspace") : raw
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if !activeConflicts.isEmpty {
                        conflictRadarBanner
                    }

                    quickActionsRow

                    if showSearchBar {
                        searchField
                    }

                    membersSection

                    if !siblingWorkspaces.isEmpty {
                        otherWorkspacesSection
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(workspaceTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
        }
        .onAppear {
            frozenAgentIds = liveMembers.map(\.agentId)
            store.scheduleWorkspaceEventsRefresh(for: workspaceId, hostId: hostId)
        }
    }

    // MARK: - Conflict Radar Banner (1-Click Resolve Parity)

    private var conflictRadarBanner: some View {
        let count = activeConflicts.count
        let latest = activeConflicts.first
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .accessibilityHidden(true)

                Text(
                    count == 1
                        ? OrbitL10n.tr("Conflict Radar")
                        : OrbitL10n.fmt("Conflict Radar (%d)", count)
                )
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.fgPrimary)

                Spacer(minLength: 4)

                Button {
                    store.hapticLight()
                    dismiss()
                    store.openWorkspaceBoard(workspaceId: workspaceId, hostId: hostId)
                } label: {
                    Text(OrbitL10n.tr("Notes"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    store.hapticSuccess()
                    store.resolveWorkspaceConflict(
                        workspaceId: workspaceId,
                        filePath: nil,
                        resolution: nil,
                        hostId: hostId
                    )
                } label: {
                    Text(count > 1 ? OrbitL10n.tr("Resolve All") : OrbitL10n.tr("Resolve"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.warning.opacity(0.16), in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if let summary = latest?.summary.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                Text(summary)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(2)
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.warning.opacity(palette.isDark ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.75)
        )
    }

    // MARK: - Quick Workspace Actions

    private var quickActionsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: OrbitSpacing.sm) {
                directoryActionPill(
                    title: OrbitL10n.tr("New Session"),
                    systemImage: "plus"
                ) {
                    OrbitHaptics.trigger(.selection)
                    let targetCwd = workspace?.cwd ?? rootCwd
                    dismiss()
                    store.startNewSessionDraft(
                        cwd: targetCwd,
                        workspaceId: workspaceId,
                        hostId: hostId
                    )
                }

                directoryActionPill(
                    title: (workspace?.boardRevision ?? 0) > 0
                        ? OrbitL10n.fmt("Notes v%llu", workspace?.boardRevision ?? 0)
                        : OrbitL10n.tr("Notes"),
                    systemImage: "doc.richtext"
                ) {
                    OrbitHaptics.trigger(.selection)
                    dismiss()
                    store.openWorkspaceBoard(workspaceId: workspaceId, hostId: hostId)
                }

                directoryActionPill(
                    title: OrbitL10n.tr("Add Collaborator"),
                    systemImage: "person.badge.plus"
                ) {
                    OrbitHaptics.trigger(.selection)
                    dismiss()
                    store.presentSheetSafely(.spawnPeer(workspaceId: workspaceId, hostId: hostId))
                }

                if hasWorktreeHandoff {
                    directoryActionPill(
                        title: OrbitL10n.tr("Handoff"),
                        systemImage: "arrow.triangle.branch"
                    ) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                        store.presentSheetSafely(.worktreeHandoff(hostId: hostId, workspaceId: workspaceId))
                    }
                }

                if workspace?.isCurated == true {
                    directoryActionPill(
                        title: OrbitL10n.tr("Rename"),
                        systemImage: "pencil"
                    ) {
                        OrbitHaptics.trigger(.selection)
                        let currentTitle = workspace?.title ?? ""
                        dismiss()
                        store.renameTarget = .workspace(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            currentTitle: currentTitle
                        )
                    }
                }
            }
        }
    }

    private func directoryActionPill(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .medium))
                    .accessibilityHidden(true)
                Text(title)
                    .font(OrbitTypography.meta(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.fgPrimary)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(palette.elevated, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Filter Search Bar (shown when >= 4 members)

    private var searchField: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)

            TextField(OrbitL10n.tr("Filter sessions…"), text: $searchQuery)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)

            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Clear Search"))
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .frame(height: 38)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    // MARK: - Sessions List (2-Line Semantic Rows + Chrome-Style Close)

    private var membersSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack {
                Text(OrbitL10n.tr("Sessions"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                    .textCase(.uppercase)
                Spacer()
                Text("\(filteredMembers.count)")
                    .font(OrbitTypography.meta(.medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgFaint)
            }
            .padding(.horizontal, 4)

            if filteredMembers.isEmpty {
                Text(
                    searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? OrbitL10n.tr("No active sessions in this workspace.")
                        : OrbitL10n.fmt("No matches for \"%@\"", searchQuery)
                )
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
                .padding(.vertical, OrbitSpacing.md)
                .padding(.horizontal, OrbitSpacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(filteredMembers.enumerated()), id: \.element.agentId) { idx, member in
                        if idx > 0 {
                            OrbitHairline()
                                .padding(.leading, 40)
                        }
                        memberRow(member)
                    }
                }
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }
        }
    }

    private func memberRow(_ agent: FfiAgentCard) -> some View {
        let isActive = store.selectedHostId == hostId
            && !store.isDraftNewSession
            && store.selectedAgentId == agent.agentId
        let isUnread = !isActive && store.isThreadUnread(hostId: hostId, agent: agent)
        let isWorktree = agent.worktreeBranch != nil || workspace?.isWorktree == true
        let signal = OrbitWorkspaceNavigationLogic.resolveSessionSignal(
            isAwaitingPermission: agent.isAwaitingPermission,
            statusLabel: agent.statusLabel,
            attentionLabel: agent.attentionLabel,
            isForegroundRunning: agent.isForegroundRunning,
            isAsyncWorkRunning: agent.isAsyncWorkRunning,
            isTimerWaiting: agent.isTimerWaiting,
            isUnread: isUnread,
            isWorktree: isWorktree
        )
        let effectiveTitle = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
            title: agent.title,
            handle: agent.handle,
            fallback: OrbitL10n.tr("New Conversation")
        )
        let rawHandle = agent.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let strippedHandle = String(rawHandle.drop(while: { $0 == "@" }))
        let semanticHandle: String? = (!strippedHandle.isEmpty && !OrbitFormatters.isGenericHarnessHandle(strippedHandle))
            ? "@\(strippedHandle)"
            : nil
        let secondary = OrbitWorkspaceNavigationLogic.resolveSessionSecondaryLine(
            effectiveTitle: effectiveTitle,
            taskSummary: agent.taskSummary,
            statusLabel: agent.statusLabel,
            worktreeBranch: agent.worktreeBranch,
            signal: signal,
            pendingPermissionTitle: nil,
            waitingApprovalLabel: OrbitL10n.tr("Approval required"),
            runningFallbackLabel: OrbitL10n.tr("Working"),
            errorFallbackLabel: OrbitL10n.tr("Error"),
            timerFallbackLabel: OrbitL10n.tr("Timer waiting"),
            remoteHostName: remoteHostName
        )
        let isRunning = signal == .running
        let relativeTime = isRunning ? "" : OrbitFormatters.relativeUpdatedTime(rfc3339: agent.updatedAtRfc3339)
        let secondaryColor: Color = {
            switch secondary.tone {
            case .warning: return palette.warning
            case .danger: return palette.danger
            case .default: return palette.fgMuted
            }
        }()
        let isPinned = store.isThreadPinned(hostId: hostId, agentId: agent.agentId)

        return HStack(spacing: OrbitSpacing.xs) {
            Button {
                OrbitHaptics.trigger(.selection)
                dismiss()
                store.selectAgent(hostId: hostId, agentId: agent.agentId)
            } label: {
                HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                    OrbitSessionSignalGlyph(signal: signal, isSelected: isActive)
                        .frame(width: 18, height: 18, alignment: .center)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(effectiveTitle)
                                .font(OrbitTypography.subhead(isActive || isUnread ? .semibold : .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let semanticHandle {
                                Text(semanticHandle)
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.subtleFill, in: Capsule())
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if !relativeTime.isEmpty {
                                Text(relativeTime)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }

                        if let secondLine = secondary.text, !secondLine.isEmpty {
                            Text(secondLine)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(secondaryColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .padding(.leading, OrbitSpacing.md)
                .padding(.vertical, 10)
                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Chrome-style quick close/archive with adjacent-tab focus (`#186`)
            Button {
                OrbitHaptics.trigger(.selection)
                store.archiveWorkspaceMemberWithAdjacentFocus(
                    hostId: hostId,
                    workspaceId: workspaceId,
                    agentId: agent.agentId
                )
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 26, height: 26)
                    .background(palette.subtleFill.opacity(0.75), in: Circle())
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.fmt("Archive %@", effectiveTitle))
        }
        .background(isActive ? palette.activeRowFill : Color.clear)
        .contextMenu {
            Button {
                dismiss()
                store.renameTarget = .agent(
                    hostId: hostId,
                    agentId: agent.agentId,
                    currentTitle: agent.title,
                    currentHandle: agent.handle
                )
            } label: {
                Label(OrbitL10n.tr("Rename"), systemImage: "pencil")
            }

            Button {
                store.togglePinThread(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label(
                    OrbitL10n.tr(isPinned ? "Unpin" : "Pin"),
                    systemImage: isPinned ? "pin.slash" : "pin"
                )
            }

            if isUnread {
                Button {
                    store.markAgentRead(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Mark Read"), systemImage: "checkmark.bubble")
                }
            } else if !isActive {
                Button {
                    store.markAgentUnread(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Mark Unread"), systemImage: "circle.inset.filled")
                }
            }

            Button {
                store.copyThreadTranscript(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label(OrbitL10n.tr("Copy Transcript"), systemImage: "doc.on.doc")
            }

            Button {
                store.archiveWorkspaceMemberWithAdjacentFocus(
                    hostId: hostId,
                    workspaceId: workspaceId,
                    agentId: agent.agentId
                )
            } label: {
                Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
            }
        }
    }

    // MARK: - Other Workspaces Real Switcher (Fixes C4)

    private var otherWorkspacesSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(OrbitL10n.tr("Other Workspaces"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .textCase(.uppercase)
                .padding(.horizontal, 4)

            LazyVStack(spacing: 0) {
                ForEach(Array(siblingWorkspaces.enumerated()), id: \.element.workspaceId) { idx, other in
                    if idx > 0 {
                        OrbitHairline()
                            .padding(.leading, 40)
                    }
                    let peerCount = store.workspaceMembers(hostId: hostId, workspaceId: other.workspaceId).count
                    Button {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                        store.openWorkspacePrimarySession(hostId: hostId, workspaceId: other.workspaceId)
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: other.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18, height: 18, alignment: .center)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(other.title.isEmpty ? OrbitFormatters.shortPath(other.cwd) : other.title)
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                if let goal = other.missionGoal?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !goal.isEmpty {
                                    Text(goal)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }

                            Spacer(minLength: 4)

                            if peerCount > 0 {
                                Text("\(peerCount)")
                                    .font(OrbitTypography.meta(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgFaint)
                            }

                            Image(systemName: "chevron.right")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }
}
