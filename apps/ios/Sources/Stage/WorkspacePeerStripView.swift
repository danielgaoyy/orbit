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

private struct SessionTabSnapshot: Equatable, Identifiable {
    let agentId: String
    let effectiveTitle: String
    let rawTitle: String
    let handle: String?
    let signal: OrbitWorkspaceNavigationLogic.SessionSignalKind
    let isActive: Bool
    let statusAccessibilityValue: String

    var id: String { agentId }
}

private struct WorkspaceSessionStripSnapshot: Equatable {
    let hostId: String?
    let agentId: String
    let activeWorkspaceId: String?
    let workspaceTitle: String
    let workspaceCwd: String
    let isCuratedWorkspace: Bool
    let shouldShowStripRow: Bool
    let conflictCount: Int
    let awaitingCount: Int
    let tabs: [SessionTabSnapshot]
    let clusterSuggestion: FfiWorkspaceClusterSuggestion?
    let localeIdentifier: String
    let palette: OrbitPalette
}

/// Desktop `#184` / `#186` parity: Unified single-row Chrome-style Workspace Session Strip
/// (`[Layers/Alert · N ▾]` Directory trigger + restrained monochrome session tabs with active
/// close/archive & adjacent-tab focus + `+` quick blank session).
struct WorkspacePeerStripView: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.orbitPalette) private var palette

    private struct WorkspaceScope: Equatable {
        let hostId: String?
        let workspaceId: String?
    }

    var body: some View {
        let agent = store.isDraftNewSession ? nil : store.activeAgent
        let isChildSubagent = agent.map {
            OrbitWorkspaceNavigationLogic.isSubagentCard(
                parentAgentId: $0.parentAgentId,
                sessionTierLabel: $0.labels["orbit.session_tier"]
            )
        } ?? false
        if let agent, !agent.isPersonalRouter, !isChildSubagent {
            let selectedHostId = store.selectedHostId
            let activeWorkspace = store.activeWorkspace
            let isCurated = activeWorkspace?.isCurated == true
            let peers = store.activeWorkspacePeers
            let conflictCount: Int = {
                guard let wsId = activeWorkspace?.workspaceId else { return 0 }
                return store.activeWorkspaceConflicts(for: wsId, hostId: selectedHostId).count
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
                var awaitingCount = 0
                let tabSnapshots: [SessionTabSnapshot] = shouldShowStripRow
                    ? peers.map { peer in
                        let isActive = peer.agentId == agent.agentId
                        if peer.isAwaitingPermission { awaitingCount += 1 }
                        let isUnread = !isActive && selectedHostId.map {
                            store.isThreadUnread(hostId: $0, agent: peer)
                        } ?? false
                        let isWorktree = peer.worktreeBranch != nil || activeWorkspace?.isWorktree == true
                        let signal = OrbitWorkspaceNavigationLogic.resolveSessionSignal(
                            isAwaitingPermission: peer.isAwaitingPermission,
                            statusLabel: peer.statusLabel,
                            attentionLabel: peer.attentionLabel,
                            isForegroundRunning: peer.isForegroundRunning,
                            isAsyncWorkRunning: peer.isAsyncWorkRunning,
                            isTimerWaiting: peer.isTimerWaiting,
                            isUnread: isUnread,
                            isWorktree: isWorktree
                        )
                        let effectiveTitle = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                            title: peer.title,
                            handle: peer.handle,
                            fallback: OrbitL10n.tr("New Conversation")
                        )
                        let statusPart: String = {
                            switch signal {
                            case .awaitingPermission: return OrbitL10n.tr("Needs permission")
                            case .error: return OrbitL10n.tr("Error")
                            case .running: return OrbitL10n.tr("Running")
                            case .manualUnread, .unread: return OrbitL10n.tr("Unread")
                            case .timer: return OrbitL10n.tr("Timer waiting")
                            case .worktree, .idle: return OrbitFormatters.localizedStatusLabel(peer.statusLabel)
                            }
                        }()
                        let cleanBranch = peer.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let statusValue = (cleanBranch?.isEmpty == false)
                            ? "\(statusPart), \(cleanBranch!)"
                            : statusPart
                        return SessionTabSnapshot(
                            agentId: peer.agentId,
                            effectiveTitle: effectiveTitle,
                            rawTitle: peer.title,
                            handle: peer.handle,
                            signal: signal,
                            isActive: isActive,
                            statusAccessibilityValue: statusValue
                        )
                    }
                    : []
                let rawTitle = activeWorkspace?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let snapshot = WorkspaceSessionStripSnapshot(
                    hostId: selectedHostId,
                    agentId: agent.agentId,
                    activeWorkspaceId: activeWorkspace?.workspaceId,
                    workspaceTitle: rawTitle.isEmpty ? OrbitL10n.tr("Workspace") : rawTitle,
                    workspaceCwd: activeWorkspace?.cwd ?? agent.cwd,
                    isCuratedWorkspace: isCurated,
                    shouldShowStripRow: shouldShowStripRow,
                    conflictCount: conflictCount,
                    awaitingCount: awaitingCount,
                    tabs: tabSnapshots,
                    clusterSuggestion: suggestion,
                    localeIdentifier: OrbitL10n.effectiveLocale.identifier,
                    palette: palette
                )

                WorkspaceSessionStripContent(store: store, snapshot: snapshot)
                    .equatable()
                    .task(id: scope) {
                        guard let hostId = scope.hostId, let workspaceId = scope.workspaceId else { return }
                        store.scheduleWorkspaceEventsRefresh(for: workspaceId, hostId: hostId)
                    }
            }
        }
    }
}

private struct WorkspaceSessionStripContent: View, Equatable {
    let store: OrbitIosStore
    let snapshot: WorkspaceSessionStripSnapshot

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.snapshot == rhs.snapshot
    }

    private var palette: OrbitPalette { snapshot.palette }

    var body: some View {
        VStack(spacing: 0) {
            if snapshot.shouldShowStripRow {
                unifiedSessionStripRow
            }

            if snapshot.conflictCount > 0, let wsId = snapshot.activeWorkspaceId {
                conflictRadarInlineBar(workspaceId: wsId)
            }

            if let suggestion = snapshot.clusterSuggestion {
                clusterSuggestionBar(suggestion: suggestion)
            }

            OrbitHairline()
        }
        .background(palette.canvas)
    }

    // MARK: - Unified Single-Row Chrome-Style Session Switcher (Desktop `#184` / `#186`)

    private var unifiedSessionStripRow: some View {
        let hasAlert = snapshot.conflictCount > 0 || snapshot.awaitingCount > 0
        let activeIndex = snapshot.tabs.firstIndex(where: \.isActive) ?? -1

        return HStack(spacing: 4) {
            // 1. Compact Directory Trigger `[Layers/Alert · N ▾]`
            if let hid = snapshot.hostId, let wsId = snapshot.activeWorkspaceId {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.presentSheetSafely(.workspaceSessionDirectory(hostId: hid, workspaceId: wsId))
                } label: {
                    HStack(spacing: 4) {
                        if hasAlert {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }

                        Text("\(snapshot.tabs.count)")
                            .font(OrbitTypography.meta(.medium))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgSecondary)

                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PeerStripPillPressStyle())
                .accessibilityLabel(OrbitL10n.fmt("%@ (%d sessions)", snapshot.workspaceTitle, snapshot.tabs.count))
                .accessibilityHint(OrbitL10n.tr("Opens Workspace Session Directory"))
                .contextMenu {
                    Button {
                        store.startNewSessionDraft(
                            cwd: snapshot.workspaceCwd,
                            workspaceId: wsId,
                            hostId: hid
                        )
                    } label: {
                        Label(OrbitL10n.tr("New Session"), systemImage: "square.and.pencil")
                    }

                    Button {
                        store.openWorkspaceBoard(workspaceId: wsId, hostId: hid)
                    } label: {
                        Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                    }

                    Button {
                        store.presentSheetSafely(.spawnPeer(workspaceId: wsId, hostId: hid))
                    } label: {
                        Label(OrbitL10n.tr("Add Collaborator"), systemImage: "person.badge.plus")
                    }

                    if snapshot.conflictCount > 0 {
                        Button {
                            store.resolveWorkspaceConflict(
                                workspaceId: wsId,
                                filePath: nil,
                                resolution: nil,
                                hostId: hid
                            )
                        } label: {
                            Label(
                                snapshot.conflictCount > 1
                                    ? OrbitL10n.tr("Resolve All Conflicts")
                                    : OrbitL10n.tr("Resolve Conflict"),
                                systemImage: "checkmark.circle"
                            )
                        }
                    }

                    if snapshot.isCuratedWorkspace {
                        Button {
                            store.renameTarget = .workspace(
                                hostId: hid,
                                workspaceId: wsId,
                                currentTitle: snapshot.workspaceTitle
                            )
                        } label: {
                            Label(OrbitL10n.tr("Rename Workspace"), systemImage: "pencil")
                        }
                    }
                }

                OrbitHairline(axis: .vertical)
                    .frame(height: 14)
            }

            // 2. Restrained Chrome-style Session Tabs
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(snapshot.tabs.enumerated()), id: \.element.id) { idx, tab in
                            let showDivider = idx > 0
                                && !tab.isActive
                                && (idx - 1) != activeIndex
                            if idx > 0 {
                                OrbitHairline(axis: .vertical)
                                    .opacity(showDivider ? 1 : 0)
                                    .frame(height: 11)
                            }
                            sessionTab(tab)
                                .id(tab.agentId)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .peerStripSoftHorizontalScrollEdgeEffect()
                .onAppear {
                    if !snapshot.agentId.isEmpty {
                        proxy.scrollTo(snapshot.agentId, anchor: .center)
                    }
                }
                .onChange(of: snapshot.agentId) { _, nextId in
                    guard !nextId.isEmpty else { return }
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(nextId, anchor: .center)
                    }
                }
            }

            // 3. Compact `+` Quick New Session in Workspace
            if let hid = snapshot.hostId, let wsId = snapshot.activeWorkspaceId {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.startNewSessionDraft(
                        cwd: snapshot.workspaceCwd,
                        workspaceId: wsId,
                        hostId: hid
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PeerStripPillPressStyle())
                .accessibilityLabel(OrbitL10n.fmt("New Session in %@", snapshot.workspaceTitle))
            }
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, OrbitSpacing.sm)
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    private func sessionTab(_ tab: SessionTabSnapshot) -> some View {
        let isAwaiting = tab.signal == .awaitingPermission
        let bgFill: Color = {
            if tab.isActive { return palette.activeRowFill }
            if isAwaiting { return palette.warning.opacity(palette.isDark ? 0.14 : 0.10) }
            return Color.clear
        }()
        let maxTabWidth: CGFloat = snapshot.tabs.count <= 1 ? 220 : 164

        return HStack(spacing: 3) {
            Button {
                if !tab.isActive {
                    OrbitHaptics.trigger(.selection)
                    if let hid = snapshot.hostId {
                        store.selectAgent(hostId: hid, agentId: tab.agentId)
                    } else {
                        store.selectAgent(tab.agentId)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    OrbitSessionSignalGlyph(signal: tab.signal, isSelected: tab.isActive, compact: true)
                        .frame(width: 12, height: 12, alignment: .center)

                    Text(tab.effectiveTitle)
                        .font(OrbitTypography.meta(tab.isActive || isAwaiting ? .semibold : .regular))
                        .foregroundStyle(tab.isActive || isAwaiting ? palette.fgPrimary : palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 8)
                .padding(.trailing, tab.isActive ? 2 : 8)
                .frame(height: 30)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tab.effectiveTitle)
            .accessibilityValue(tab.statusAccessibilityValue)
            .accessibilityAddTraits(tab.isActive ? .isSelected : [])

            if tab.isActive, let hid = snapshot.hostId, let wsId = snapshot.activeWorkspaceId {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.archiveWorkspaceMemberWithAdjacentFocus(
                        hostId: hid,
                        workspaceId: wsId,
                        agentId: tab.agentId
                    )
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 2)
                .accessibilityLabel(OrbitL10n.fmt("Archive %@", tab.effectiveTitle))
            }
        }
        .frame(maxWidth: maxTabWidth, alignment: .leading)
        .background(bgFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .frame(minHeight: OrbitSpacing.hitTarget)
        .contextMenu {
            if let hid = snapshot.hostId {
                Button {
                    store.renameTarget = .agent(
                        hostId: hid,
                        agentId: tab.agentId,
                        currentTitle: tab.rawTitle,
                        currentHandle: tab.handle
                    )
                } label: {
                    Label(OrbitL10n.tr("Rename"), systemImage: "pencil")
                }

                Button {
                    store.summarizeAgent(tab.agentId, hostId: hid)
                } label: {
                    Label(OrbitL10n.tr("AI Update Summary"), systemImage: "sparkles")
                }
            }

            if let wsId = snapshot.activeWorkspaceId {
                Button {
                    store.openWorkspaceBoard(workspaceId: wsId, hostId: snapshot.hostId)
                } label: {
                    Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                }
            }

            if let hid = snapshot.hostId, let wsId = snapshot.activeWorkspaceId {
                Button {
                    store.archiveWorkspaceMemberWithAdjacentFocus(
                        hostId: hid,
                        workspaceId: wsId,
                        agentId: tab.agentId
                    )
                } label: {
                    Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
                }
            }
        }
    }

    // MARK: - Inline Conflict Radar Strip (1-Click Resolve)

    private func conflictRadarInlineBar(workspaceId: String) -> some View {
        let count = snapshot.conflictCount
        let label = count == 1
            ? OrbitL10n.fmt("%d Conflict", count)
            : OrbitL10n.fmt("%d Conflicts", count)
        return HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.warning)
                .accessibilityHidden(true)

            Text(label)
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.warning)
                .monospacedDigit()
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                store.hapticLight()
                store.openWorkspaceBoard(workspaceId: workspaceId, hostId: snapshot.hostId)
            } label: {
                Text(OrbitL10n.tr("Notes"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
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
                    hostId: snapshot.hostId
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
            .buttonStyle(PeerStripPillPressStyle())
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 2)
        .background(palette.warning.opacity(palette.isDark ? 0.10 : 0.07))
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
                        store.moveAgentToWorkspace(
                            agentId: snapshot.agentId,
                            targetWorkspaceId: prevId,
                            hostId: snapshot.hostId
                        )
                    } else {
                        store.moveAgentToWorkspace(
                            agentId: snapshot.agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true,
                            hostId: snapshot.hostId
                        )
                    }
                    store.dismissClusterSuggestion(snapshot.agentId, hostId: snapshot.hostId)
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
                        targetWorkspaceId: suggestion.targetWorkspaceId,
                        hostId: snapshot.hostId
                    )
                    store.dismissClusterSuggestion(snapshot.agentId, hostId: snapshot.hostId)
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
                store.dismissClusterSuggestion(snapshot.agentId, hostId: snapshot.hostId)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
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
        .padding(.vertical, 2)
        .background(palette.accentViolet.opacity(palette.isDark ? 0.10 : 0.06))
    }
}
