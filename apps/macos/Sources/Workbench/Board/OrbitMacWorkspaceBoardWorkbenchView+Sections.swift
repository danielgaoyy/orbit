import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Mission Board Cards, Conflicts, Active Peers, Touched Files, Activity Feed & Reset Sheet

extension OrbitMacWorkspaceBoardWorkbenchView {
    @ViewBuilder
    func missionGoalCard(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        goal: String
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "target")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    Text(OrbitL10n.tr("Mission Goal"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer()
                    if !isEditingGoal {
                        Button(OrbitL10n.tr("Edit")) {
                            goalDraft = goal
                            isEditingGoal = true
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    }
                }

                if isEditingGoal {
                    TextField(OrbitL10n.tr("Describe the shared mission goal…"), text: $goalDraft, axis: .vertical)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2...5)
                        .orbitQuietFieldChrome(
                            palette: palette,
                            height: nil,
                            cornerRadius: 6,
                            horizontalPadding: 8,
                            verticalPadding: 6
                        )
                    HStack(spacing: 6) {
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) { isEditingGoal = false }
                            .controlSize(.small)
                        Button(OrbitL10n.tr("Save Goal")) {
                            commitGoalUpdate(hostId: hostId, workspaceId: workspaceId)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    Text(goal.isEmpty ? OrbitL10n.tr("No mission goal set yet. Click Edit to define the shared objective.") : goal)
                        .font(.system(size: 13))
                        .foregroundStyle(goal.isEmpty ? palette.fgMuted : palette.fgSecondary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    func conflictAlertsSection(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        conflicts: [FfiWorkspaceEvent]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(
                    OrbitL10n.fmt("File Conflicts (%d)", conflicts.count),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.danger)
                Spacer()
                if conflicts.count > 1 {
                    Button(OrbitL10n.tr("Mark All Resolved")) {
                        store.resolveWorkspaceConflict(hostId: hostId, workspaceId: workspaceId, filePath: nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            ForEach(conflicts, id: \.seq) { conflict in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let path = conflict.filePath, !path.isEmpty {
                            Text(path)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                        }
                        Text(conflict.summary)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    Spacer(minLength: 6)
                    Button(OrbitL10n.tr("Resolve")) {
                        store.resolveWorkspaceConflict(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            filePath: conflict.filePath
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                .padding(10)
                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.danger.opacity(0.28), lineWidth: 0.5)
                )
            }
        }
    }

    @ViewBuilder
    func activePeersSection(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        peers: [FfiAgentCard]
    ) -> some View {
        let scopedPeerCwd = activeWorkspace?.cwd ?? scopeContext.validCwd ?? ""

        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        OrbitL10n.fmt("Active Peers (%d)", peers.count),
                        systemImage: "person.2"
                    )
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    Spacer()
                    Button {
                        guard !scopedPeerCwd.isEmpty else {
                            store.showToast(OrbitL10n.tr("Select a workspace folder on this host first"), style: .warning)
                            return
                        }
                        store.spawnWorkspacePeer(hostId: hostId, workspaceId: workspaceId, cwd: scopedPeerCwd)
                    } label: {
                        Label(OrbitL10n.tr("Spawn Peer"), systemImage: "plus")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(scopedPeerCwd.isEmpty)
                }

                if peers.isEmpty {
                    Text(OrbitL10n.tr("No active peers in this mission workspace."))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                } else {
                    let peerAvatars = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                    VStack(spacing: 4) {
                        ForEach(peers, id: \.agentId) { peer in
                            let label = peer.handle.map { "@\($0)" } ?? (peer.title.isEmpty ? peer.agentId : peer.title)
                            let isCurrentMain = store.activeScope?.agentId == peer.agentId && store.activeScope?.hostId == hostId
                            let peerStatus = orbitPeerAvatarStatus(for: peer)
                            HStack(spacing: 8) {
                                OrbitSubagentAvatarView(
                                    seed: peer.agentId,
                                    size: 22,
                                    assetOverride: peerAvatars[peer.agentId],
                                    status: peerStatus,
                                    showStatusBadge: peerStatus.isTerminal
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(label)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    HStack(spacing: 4) {
                                        OrbitProviderIcon(provider: peer.provider, size: 11)
                                        if let branch = peer.worktreeBranch, !branch.isEmpty {
                                            Text(branch)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                Spacer(minLength: 4)
                                if isCurrentMain {
                                    Text(OrbitL10n.tr("Main"))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())
                                } else {
                                    Button(OrbitL10n.tr("Split")) {
                                        scopeContext.openInspectorTab(
                                            .peerSplit,
                                            title: label,
                                            targetId: "\(hostId)::\(peer.agentId)",
                                            store: store
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if !isCurrentMain {
                                    scopeContext.openInspectorTab(
                                        .peerSplit,
                                        title: label,
                                        targetId: "\(hostId)::\(peer.agentId)",
                                        store: store
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    func touchedFilesSection(palette: OrbitPalette, files: [String]) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    OrbitL10n.fmt("Touched Files (%d)", files.count),
                    systemImage: "doc"
                )
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(files, id: \.self) { path in
                        Button {
                            scopeContext.openInspectorTab(
                                .fileViewer,
                                title: OrbitPathLogic.basename(path),
                                targetId: path,
                                store: store
                            )
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Text(OrbitPathLogic.basename(path))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(path)
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    func activityFeedSection(
        palette: OrbitPalette,
        totalCount: Int,
        coalescedEvents: [OrbitBoardDerivedStateLogic.CoalescedActivityItem]
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    isActivityExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isActivityExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.fmt("Activity (%d)", totalCount))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)

                if isActivityExpanded {
                    if coalescedEvents.isEmpty {
                        Text(OrbitL10n.tr("No workspace activity recorded yet."))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgMuted)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(coalescedEvents) { item in
                                let ev = item.leadEvent
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: iconForWorkspaceEvent(ev.kind))
                                        .font(.system(size: 11))
                                        .foregroundStyle(colorForWorkspaceEvent(ev.kind, palette: palette))
                                        .padding(.top, 2)
                                        .frame(width: 14)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 5) {
                                            if let handle = ev.agentHandle, !handle.isEmpty {
                                                Text("@\(handle)")
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(palette.fgPrimary)
                                            }
                                            Text(ev.summary)
                                                .font(.system(size: 13))
                                                .foregroundStyle(palette.fgSecondary)
                                                .lineLimit(2)
                                            if item.count > 1 {
                                                Text("×\(item.count)")
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                                                    .foregroundStyle(palette.fgMuted)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(palette.subtleFill, in: Capsule())
                                            }
                                        }

                                        if !item.distinctFiles.isEmpty {
                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 5) {
                                                    ForEach(Array(item.distinctFiles.prefix(4)), id: \.self) { file in
                                                        Button {
                                                            scopeContext.openInspectorTab(
                                                                .fileViewer,
                                                                title: OrbitPathLogic.basename(file),
                                                                targetId: file,
                                                                store: store
                                                            )
                                                        } label: {
                                                            Text(OrbitPathLogic.basename(file))
                                                                .font(.system(size: 11, design: .monospaced))
                                                                .foregroundStyle(palette.fgMuted)
                                                                .padding(.horizontal, 6)
                                                                .padding(.vertical, 2)
                                                                .background(palette.drawer, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                                        }
                                                        .buttonStyle(.plain)
                                                        .help(file)
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    Text(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: ev.createdAtRfc3339))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    func resetBoardSheet(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(OrbitL10n.tr("Reset Mission Board"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Text(OrbitL10n.tr("Clears BOARD.md to a fresh mission template. Optionally set a new goal or preserve key notes."))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgSecondary)

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("New Goal (Optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Leave empty to keep current goal…"), text: $resetNewGoalDraft)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgPrimary)
                    .orbitQuietFieldChrome(palette: palette, height: 26, cornerRadius: 6)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Keep Notes (Optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Notes or constraints to carry forward…"), text: $resetKeepNotesDraft, axis: .vertical)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2...4)
                    .orbitQuietFieldChrome(
                        palette: palette,
                        height: nil,
                        cornerRadius: 6,
                        horizontalPadding: 8,
                        verticalPadding: 6
                    )
            }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    isResetSheetOpen = false
                }
                Button(OrbitL10n.tr("Reset Board"), role: .destructive) {
                    let goal = resetNewGoalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let notes = resetKeepNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    isResetSheetOpen = false
                    Task { @MainActor in
                        await store.resetActiveWorkspaceBoard(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            newGoal: goal.isEmpty ? nil : goal,
                            keepNotes: notes.isEmpty ? nil : notes
                        )
                        store.requestWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
                        hasCasConflict = false
                        hasUnsavedBoardDraft = false
                        let latest = store.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
                        boardDraft = latest?.content ?? ""
                        loadedRevision = latest?.revision
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.danger)
            }
        }
        .padding(18)
        .frame(width: 400)
    }

    func iconForBoardSection(_ kind: OrbitBoardSectionKind) -> String {
        switch kind {
        case .decisions: return "checkmark.seal"
        case .tasks: return "checklist"
        case .findings: return "lightbulb"
        case .custom: return "doc.text"
        }
    }

    func iconForWorkspaceEvent(_ kind: FfiWorkspaceEventKind) -> String {
        switch kind {
        case .peerJoined: return "person.badge.plus"
        case .peerFinished: return "checkmark.circle"
        case .boardUpdated: return "rectangle.3.group"
        case .peerMessage: return "bubble.left"
        case .fileEdited: return "doc"
        case .conflictWarning: return "exclamationmark.triangle.fill"
        case .conflictResolved: return "checkmark.shield"
        case .workspaceMerged: return "arrow.triangle.merge"
        }
    }

    func colorForWorkspaceEvent(_ kind: FfiWorkspaceEventKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .conflictWarning: return palette.danger
        case .conflictResolved: return palette.direct
        default: return palette.fgMuted
        }
    }
}
