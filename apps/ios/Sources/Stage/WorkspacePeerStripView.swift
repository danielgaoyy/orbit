import SwiftUI

private struct PeerStripPillPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.68 : 1.0)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.97 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private extension View {
    @ViewBuilder
    func peerStripSoftHorizontalScrollEdgeEffect() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .horizontal)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

private struct PeerTabSnapshot: Equatable, Identifiable {
    let agentId: String
    let label: String
    let title: String
    let handle: String?
    let provider: FfiProviderKind
    let isActive: Bool
    let isAwaitingPermission: Bool
    let isRunning: Bool
    let isManualUnread: Bool
    let isTimerWaiting: Bool
    let isUnreadIdle: Bool
    let worktreeBranch: String?
    let statusAccessibilityValue: String

    var id: String { agentId }
}

private struct WorkspaceOptionSnapshot: Equatable, Identifiable {
    let workspaceId: String
    let title: String
    let missionGoal: String?
    let isSelected: Bool

    var id: String { workspaceId }
}

private struct WorkspacePeerStripSnapshot: Equatable {
    let hostId: String?
    let agentId: String
    let activeWorkspaceId: String?
    let workspaceTitle: String
    let workspaceRawTitle: String
    let isCuratedWorkspace: Bool
    let boardRevision: UInt64
    let shouldShowStripRow: Bool
    let showPeerTabs: Bool
    let showBoardButton: Bool
    let showSpawnPeerButton: Bool
    let showHandoffButton: Bool
    let conflictCount: Int
    let peers: [PeerTabSnapshot]
    let curatedWorkspaces: [WorkspaceOptionSnapshot]
    let clusterSuggestion: FfiWorkspaceClusterSuggestion?
    let projectRoot: String
    let projectName: String
    let isGitRepo: Bool
    let localeIdentifier: String
    let palette: OrbitPalette
}

/// Desktop-parity Mission Workspace Peer Strip, Cluster Suggestion Pill,
/// Conflict Radar, Shared Blackboard trigger, Worktree Handoff, and `+ Peer` spawner.
struct WorkspacePeerStripView: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.orbitPalette) private var palette

    private struct WorkspaceScope: Equatable {
        let hostId: String?
        let workspaceId: String?
    }

    var body: some View {
        let agent = store.isDraftNewSession ? nil : store.activeAgent
        let isChildSubagent = agent?.parentAgentId.map { !$0.isEmpty } ?? false
        if let agent, !isChildSubagent {
            let selectedHostId = store.selectedHostId
            let activeWorkspace = store.activeWorkspace
            let isCurated = activeWorkspace?.isCurated == true
            let peers = store.activeWorkspacePeers
            let detail = selectedHostId.flatMap { store.detail(forHostId: $0) }
            // Pure read-only active conflict count from live host detail snapshot (refresh stays in `.task`).
            let conflictCount: Int = {
                guard let wsId = activeWorkspace?.workspaceId,
                      let events = detail?.workspaceEvents[wsId] else {
                    return 0
                }
                let allPeersIdle = OrbitIosStore.areWorkspacePeersIdle(
                    agents: detail?.agents ?? [],
                    workspaceId: wsId
                )
                return OrbitIosStore.activeWorkspaceConflicts(
                    from: events,
                    allPeersIdle: allPeersIdle
                ).count
            }()
            let shouldShowStripRow = OrbitSidebarLogic.shouldShowWorkspacePeerStrip(
                isExplicitCluster: isCurated,
                peerCount: peers.count,
                hasConflictWarning: conflictCount > 0,
                groupTitle: activeWorkspace?.title
            )
            let suggestion = agent.clusterSuggestion

            if shouldShowStripRow || suggestion != nil {
                let scope = WorkspaceScope(hostId: selectedHostId, workspaceId: activeWorkspace?.workspaceId)
                let curatedWorkspaces = shouldShowStripRow ? store.activeProjectCuratedWorkspaces : []
                let projectRoot = shouldShowStripRow ? store.activeProjectRoot : ""
                let projectName = shouldShowStripRow
                    ? (store.activeProjectGroup?.name ?? OrbitFormatters.shortPath(projectRoot))
                    : ""
                let isGitRepo = shouldShowStripRow
                    ? (store.activeProjectGroup?.isGitRepo ?? (store.activeGitBranch != nil))
                    : false
                let peerSnapshots: [PeerTabSnapshot] = shouldShowStripRow && (isCurated || peers.count > 1)
                    ? peers.map { peer in
                        let isActive = peer.agentId == agent.agentId
                        let trimmedHandle = peer.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let strippedHandle = trimmedHandle.drop { $0 == "@" }
                        let label = !strippedHandle.isEmpty
                            ? "@\(strippedHandle)"
                            : OrbitFormatters.semanticAgentTabLabel(
                                handle: peer.handle,
                                title: peer.title,
                                taskSummary: peer.taskSummary,
                                agentId: peer.agentId
                            )
                        let isRunning = peer.isForegroundRunning || peer.isAsyncWorkRunning
                        let isManualUnread = peer.attentionLabel == "manual_unread" && !isActive
                        let isUnreadIdle = peer.isUnread && !isActive && !peer.isSessionInFlight
                        let branch = peer.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanBranch = (branch?.isEmpty == false) ? branch : nil
                        let statusPart: String = {
                            if peer.isAwaitingPermission { return OrbitL10n.tr("Needs permission") }
                            if isRunning { return OrbitL10n.tr("Running") }
                            if isManualUnread || isUnreadIdle { return OrbitL10n.tr("Unread") }
                            if peer.isTimerWaiting { return OrbitL10n.tr("Timer waiting") }
                            return OrbitFormatters.localizedStatusLabel(peer.statusLabel)
                        }()
                        let statusValue = cleanBranch.map { "\(statusPart), \($0)" } ?? statusPart
                        return PeerTabSnapshot(
                            agentId: peer.agentId,
                            label: label,
                            title: peer.title,
                            handle: peer.handle,
                            provider: peer.provider,
                            isActive: isActive,
                            isAwaitingPermission: peer.isAwaitingPermission,
                            isRunning: isRunning,
                            isManualUnread: isManualUnread,
                            isTimerWaiting: peer.isTimerWaiting,
                            isUnreadIdle: isUnreadIdle,
                            worktreeBranch: cleanBranch,
                            statusAccessibilityValue: statusValue
                        )
                    }
                    : []
                let hasAnyWorktree = activeWorkspace?.isWorktree == true
                    || agent.worktreeBranch != nil
                    || peers.contains(where: { $0.worktreeBranch != nil })
                let boardRevision = activeWorkspace?.boardRevision ?? 0
                let rawTitle = activeWorkspace?.title ?? OrbitL10n.tr("Workspace")
                let snapshot = WorkspacePeerStripSnapshot(
                    hostId: selectedHostId,
                    agentId: agent.agentId,
                    activeWorkspaceId: activeWorkspace?.workspaceId,
                    workspaceTitle: isCurated ? rawTitle : OrbitL10n.tr("Unassigned"),
                    workspaceRawTitle: rawTitle,
                    isCuratedWorkspace: isCurated,
                    boardRevision: boardRevision,
                    shouldShowStripRow: shouldShowStripRow,
                    showPeerTabs: isCurated || peers.count > 1,
                    showBoardButton: activeWorkspace != nil && (isCurated || peers.count > 1 || boardRevision > 0),
                    showSpawnPeerButton: activeWorkspace != nil && (isCurated || peers.count > 1),
                    showHandoffButton: activeWorkspace != nil && hasAnyWorktree,
                    conflictCount: conflictCount,
                    peers: peerSnapshots,
                    curatedWorkspaces: curatedWorkspaces.map { ws in
                        let cleanGoal = ws.missionGoal?.trimmingCharacters(in: .whitespacesAndNewlines)
                        return WorkspaceOptionSnapshot(
                            workspaceId: ws.workspaceId,
                            title: ws.title,
                            missionGoal: (cleanGoal?.isEmpty == false) ? cleanGoal : nil,
                            isSelected: ws.workspaceId == agent.workspaceId
                        )
                    },
                    clusterSuggestion: suggestion,
                    projectRoot: projectRoot,
                    projectName: projectName,
                    isGitRepo: isGitRepo,
                    localeIdentifier: OrbitL10n.effectiveLocale.identifier,
                    palette: palette
                )

                WorkspacePeerStripContent(store: store, snapshot: snapshot)
                    .equatable()
                    .task(id: scope) {
                        guard let hostId = scope.hostId, let workspaceId = scope.workspaceId else { return }
                        store.scheduleWorkspaceEventsRefresh(for: workspaceId, hostId: hostId)
                    }
            }
        }
    }
}

private struct WorkspacePeerStripContent: View, Equatable {
    let store: OrbitIosStore
    let snapshot: WorkspacePeerStripSnapshot

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.snapshot == rhs.snapshot
    }

    private var palette: OrbitPalette { snapshot.palette }

    var body: some View {
        VStack(spacing: 0) {
            if snapshot.shouldShowStripRow {
                workspaceStripRow
            }

            if let suggestion = snapshot.clusterSuggestion {
                clusterSuggestionBar(suggestion: suggestion)
            }
            OrbitHairline()
        }
        .background(palette.canvas)
    }

    // MARK: - Workspace Switcher + Peer Tabs + Board & +Peer

    private var workspaceStripRow: some View {
        // Horizontal ScrollView participates automatically in `DrawerEdgePanBridge.Coordinator`
        // scroll-offset arbitration (Parity-2); edge fade overlays remain hit-test transparent.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // 1. Native SwiftUI Workspace Switcher Menu (non-interactive Section headers)
                workspaceSwitcherMenu

                // 2. Peer Tabs (when curated workspace or > 1 peer)
                if snapshot.showPeerTabs {
                    ForEach(snapshot.peers) { peer in
                        peerTabPill(peer: peer)
                    }
                }

                // 3. Conflict Radar Badge
                if snapshot.conflictCount > 0, let wsId = snapshot.activeWorkspaceId {
                    let conflictLabel = snapshot.conflictCount == 1
                        ? OrbitL10n.fmt("%d Conflict", snapshot.conflictCount)
                        : OrbitL10n.fmt("%d Conflicts", snapshot.conflictCount)
                    Button {
                        store.hapticLight()
                        store.openWorkspaceBoard(workspaceId: wsId)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                                .accessibilityHidden(true)
                            Text(conflictLabel)
                                .font(OrbitTypography.meta(.semibold))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 28)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PeerStripPillPressStyle())
                    .accessibilityLabel(conflictLabel)
                    .accessibilityHint(OrbitL10n.tr("Open Mission Board"))
                }

                // 4. Shared Blackboard Button
                if snapshot.showBoardButton, let wsId = snapshot.activeWorkspaceId {
                    let boardLabel = snapshot.boardRevision > 0
                        ? OrbitL10n.fmt("Board v%llu", snapshot.boardRevision)
                        : OrbitL10n.tr("Board")
                    Button {
                        store.hapticLight()
                        store.openWorkspaceBoard(workspaceId: wsId)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.richtext")
                                .font(.system(size: 11, weight: .medium))
                                .accessibilityHidden(true)
                            Text(boardLabel)
                                .font(OrbitTypography.meta(.medium))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PeerStripPillPressStyle())
                    .accessibilityLabel(boardLabel)
                    .accessibilityHint(OrbitL10n.tr("Open Mission Board"))
                }

                // 5. + Peer Button
                if snapshot.showSpawnPeerButton, let wsId = snapshot.activeWorkspaceId {
                    Button {
                        store.hapticLight()
                        store.presentSheetSafely(.spawnPeer(workspaceId: wsId, hostId: snapshot.hostId))
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 10.5, weight: .bold))
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Peer"))
                                .font(OrbitTypography.meta(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PeerStripPillPressStyle())
                    .accessibilityLabel(OrbitL10n.tr("Add Peer"))
                }

                // 6. Worktree Handoff Button
                if snapshot.showHandoffButton, let wsId = snapshot.activeWorkspaceId {
                    Button {
                        store.hapticLight()
                        store.presentSheetSafely(.worktreeHandoff(workspaceId: wsId))
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.swap")
                                .font(.system(size: 10.5, weight: .semibold))
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Handoff"))
                                .font(OrbitTypography.meta(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 28)
                        .background(palette.accentSky.opacity(0.12), in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.accentSky.opacity(0.28), lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PeerStripPillPressStyle())
                    .accessibilityLabel(OrbitL10n.tr("Worktree Handoff"))
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
        }
        .peerStripSoftHorizontalScrollEdgeEffect()
        .overlay(alignment: .leading) {
            LinearGradient(
                colors: [palette.canvas, palette.canvas.opacity(0)],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 14)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .trailing) {
            LinearGradient(
                colors: [palette.canvas, palette.canvas.opacity(0)],
                startPoint: .trailing,
                endPoint: .leading
            )
            .frame(width: 14)
            .allowsHitTesting(false)
        }
    }

    private var workspaceSwitcherMenu: some View {
        let statusSuffix = snapshot.isCuratedWorkspace
            ? OrbitL10n.tr("Active")
            : OrbitL10n.tr("Unassigned")
        return Menu {
            Section("\(OrbitL10n.tr("Mission Workspace")) · \(statusSuffix)") {
                Button {
                    store.hapticLight()
                    store.organizeProjectWorkspaces(
                        projectRoot: snapshot.projectRoot,
                        agentIds: [snapshot.agentId],
                        autoApply: true
                    )
                } label: {
                    Label(OrbitL10n.tr("AI Organize Session"), systemImage: "sparkles")
                }

                Button {
                    store.hapticLight()
                    store.summarizeAgent(snapshot.agentId)
                } label: {
                    Label(OrbitL10n.tr("AI Summarize Title & Summary"), systemImage: "text.badge.star")
                }

                if snapshot.isCuratedWorkspace, let wsId = snapshot.activeWorkspaceId {
                    Button {
                        store.hapticLight()
                        store.openWorkspaceBoard(workspaceId: wsId)
                    } label: {
                        Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                    }

                    if let hid = snapshot.hostId {
                        Button {
                            store.hapticLight()
                            store.renameTarget = .workspace(
                                hostId: hid,
                                workspaceId: wsId,
                                currentTitle: snapshot.workspaceRawTitle
                            )
                        } label: {
                            Label(OrbitL10n.tr("Rename Workspace"), systemImage: "pencil")
                        }
                    }
                }
            }

            if !snapshot.curatedWorkspaces.isEmpty {
                Section(OrbitL10n.tr("Switch Workspace")) {
                    ForEach(snapshot.curatedWorkspaces) { ws in
                        Button {
                            if !ws.isSelected {
                                store.hapticLight()
                                store.moveAgentToWorkspace(
                                    agentId: snapshot.agentId,
                                    targetWorkspaceId: ws.workspaceId
                                )
                            }
                        } label: {
                            Text(ws.title)
                            if let goal = ws.missionGoal {
                                Text(goal)
                            }
                            Image(systemName: ws.isSelected ? "checkmark" : "square.stack.3d.up")
                        }
                    }
                }
            }

            Section {
                Button {
                    store.hapticLight()
                    store.presentSheetSafely(.createWorkspace(
                        hostId: snapshot.hostId,
                        projectRoot: snapshot.projectRoot,
                        projectName: snapshot.projectName,
                        isGitRepo: snapshot.isGitRepo,
                        moveAgentId: snapshot.agentId
                    ))
                } label: {
                    Label(OrbitL10n.tr("New Workspace & Move Here"), systemImage: "plus.rectangle.on.folder")
                }

                if snapshot.isCuratedWorkspace {
                    Button {
                        store.hapticLight()
                        store.moveAgentToWorkspace(
                            agentId: snapshot.agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true
                        )
                    } label: {
                        Label(OrbitL10n.tr("Move to Unassigned"), systemImage: "tray")
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: snapshot.isCuratedWorkspace ? "square.stack.3d.up" : "tray")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(snapshot.isCuratedWorkspace ? palette.accentViolet : palette.fgMuted)
                    .accessibilityHidden(true)

                Text(snapshot.workspaceTitle)
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(
                snapshot.isCuratedWorkspace
                    ? palette.accentViolet.opacity(palette.isDark ? 0.16 : 0.10)
                    : palette.subtleFill,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    snapshot.isCuratedWorkspace ? palette.accentViolet.opacity(0.28) : palette.hairline,
                    lineWidth: 0.5
                )
            )
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.tr("Mission Workspace"))
        .accessibilityValue(snapshot.workspaceTitle)
    }

    private func peerTabPill(peer: PeerTabSnapshot) -> some View {
        Button {
            if !peer.isActive {
                store.hapticLight()
                store.selectAgent(peer.agentId)
            }
        } label: {
            HStack(spacing: 5) {
                if peer.isAwaitingPermission {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                } else if peer.isRunning {
                    OrbitSpinnerRingView(color: peer.isActive ? palette.primary : palette.fgSecondary, size: 11)
                        .accessibilityHidden(true)
                } else if peer.isManualUnread {
                    Circle()
                        .fill(palette.accentSky)
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityHidden(true)
                } else if peer.isTimerWaiting {
                    Image(systemName: "timer")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                } else if peer.isUnreadIdle {
                    Circle()
                        .fill(palette.accentSky)
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityHidden(true)
                } else {
                    OrbitProviderIcon(provider: peer.provider, size: 12)
                        .accessibilityHidden(true)
                }

                Text(peer.label)
                    .font(OrbitTypography.meta(peer.isActive ? .semibold : .medium))
                    .foregroundStyle(peer.isActive ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)

                if peer.worktreeBranch != nil {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 28)
            .background(
                peer.isActive ? palette.activeRowFill : Color.clear,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    peer.isActive ? palette.hairline : palette.hairline.opacity(0.6),
                    lineWidth: 0.5
                )
            )
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(PeerStripPillPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(peer.label)
        .accessibilityValue(peer.statusAccessibilityValue)
        .accessibilityAddTraits(peer.isActive ? .isSelected : [])
        .contextMenu {
            if let hid = snapshot.hostId {
                Button {
                    store.renameTarget = .agent(
                        hostId: hid,
                        agentId: peer.agentId,
                        currentTitle: peer.title,
                        currentHandle: peer.handle
                    )
                } label: {
                    Label(OrbitL10n.tr("Rename Tab / Handle"), systemImage: "pencil")
                }

                Button {
                    store.summarizeAgent(peer.agentId)
                } label: {
                    Label(OrbitL10n.tr("AI Update Label & Summary"), systemImage: "sparkles")
                }
            }

            if let wsId = snapshot.activeWorkspaceId {
                Button {
                    store.openWorkspaceBoard(workspaceId: wsId)
                } label: {
                    Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                }
            }
        }
    }

    // MARK: - Cluster Suggestion / Auto-Cluster Banner

    private func clusterSuggestionBar(
        suggestion: FfiWorkspaceClusterSuggestion
    ) -> some View {
        let bannerText = suggestion.autoApplied
            ? OrbitL10n.fmt("Auto-grouped into \"%@\"", suggestion.targetWorkspaceTitle)
            : OrbitL10n.fmt("Suggested workspace: \"%@\"", suggestion.targetWorkspaceTitle)

        return HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.accentViolet)
                .accessibilityHidden(true)

            Text(bannerText)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .padding(.leading, 2)

            Spacer(minLength: 4)

            if suggestion.autoApplied {
                Button {
                    store.hapticLight()
                    if let prevId = suggestion.previousWorkspaceId, !prevId.isEmpty {
                        store.moveAgentToWorkspace(agentId: snapshot.agentId, targetWorkspaceId: prevId)
                    } else {
                        store.moveAgentToWorkspace(
                            agentId: snapshot.agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true
                        )
                    }
                    store.dismissClusterSuggestion(snapshot.agentId)
                } label: {
                    Text(OrbitL10n.tr("Undo"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentViolet)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.accentViolet.opacity(0.14), in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PeerStripPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Undo"))
                .accessibilityHint(bannerText)
            } else {
                Button {
                    store.hapticLight()
                    store.moveAgentToWorkspace(
                        agentId: snapshot.agentId,
                        targetWorkspaceId: suggestion.targetWorkspaceId
                    )
                    store.dismissClusterSuggestion(snapshot.agentId)
                } label: {
                    Text(OrbitL10n.tr("Move"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentViolet)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.accentViolet.opacity(0.14), in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PeerStripPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Move"))
                .accessibilityHint(bannerText)
            }

            Button {
                store.hapticLight()
                store.dismissClusterSuggestion(snapshot.agentId)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 28, height: 28)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PeerStripPillPressStyle())
            .accessibilityLabel(OrbitL10n.tr("Dismiss"))
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.sm)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .background(palette.accentViolet.opacity(palette.isDark ? 0.10 : 0.06))
    }
}
