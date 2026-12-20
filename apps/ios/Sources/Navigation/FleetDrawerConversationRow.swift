import SwiftUI
import UIKit

// MARK: - Conversation Rows & Workspace Move Menu

@MainActor
struct MoveAgentToWorkspaceMenu: View {
    let store: OrbitIosStore
    @ObservedObject var sidebarState: OrbitSidebarState
    let hostId: String
    let agentId: String
    let currentWorkspaceId: String
    let projectId: String?
    let projectRoot: String
    let projectName: String
    let isCompactOverlay: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let workspaces = projectId.flatMap { sidebarState.curatedActiveWorkspacesByProjectId[$0] } ?? []
        let isGitRepo = projectId.flatMap { sidebarState.projectsById[$0]?.isGitRepo } ?? false
        Menu {
            if !workspaces.isEmpty {
                Section {
                    ForEach(workspaces) { ws in
                        Button {
                            store.moveAgentToWorkspace(
                                agentId: agentId,
                                targetWorkspaceId: ws.workspaceId,
                                hostId: hostId
                            )
                        } label: {
                            Label(
                                ws.title,
                                systemImage: ws.workspaceId == currentWorkspaceId ? "checkmark" : "square.stack.3d.up"
                            )
                        }
                    }
                }
            }

            Section {
                Button {
                    if isCompactOverlay {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                            store.isDrawerOpen = false
                        }
                    }
                    store.presentSheetSafely(.createWorkspace(
                        hostId: hostId,
                        projectRoot: projectRoot,
                        projectName: projectName,
                        isGitRepo: isGitRepo,
                        moveAgentId: agentId
                    ))
                } label: {
                    Label(OrbitL10n.tr("New Workspace…"), systemImage: "plus.rectangle.on.folder")
                }

                if !currentWorkspaceId.isEmpty {
                    Button {
                        store.moveAgentToWorkspace(
                            agentId: agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true,
                            hostId: hostId
                        )
                    } label: {
                        Label(OrbitL10n.tr("Move to Unassigned"), systemImage: "tray")
                    }
                }
            }
        } label: {
            Label(OrbitL10n.tr("Move to Workspace"), systemImage: "folder.badge.gearshape")
        }
    }
}

@MainActor
struct FleetDrawerConversationRow: View, Equatable {
    let store: OrbitIosStore
    let row: OrbitSidebarConversationRow
    let section: OrbitSidebarDisplayRow.Section
    let isIndented: Bool
    let hasMultipleHosts: Bool
    let hostCompactLabel: String?
    let activeGoalStatus: FfiGoalStatus?
    let isCompactOverlay: Bool
    let onRequestDelete: (String, String, String, FfiProviderKind) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store,
              lhs.section == rhs.section,
              lhs.isIndented == rhs.isIndented,
              lhs.hasMultipleHosts == rhs.hasMultipleHosts,
              lhs.hostCompactLabel == rhs.hostCompactLabel,
              lhs.activeGoalStatus == rhs.activeGoalStatus,
              lhs.isCompactOverlay == rhs.isCompactOverlay,
              lhs.row.isSelected == rhs.row.isSelected,
              lhs.row.isPinned == rhs.row.isPinned,
              lhs.row.isUnread == rhs.row.isUnread,
              lhs.row.hasUnsentDraft == rhs.row.hasUnsentDraft,
              lhs.row.rightLabel == rhs.row.rightLabel,
              lhs.row.modelLabel == rhs.row.modelLabel,
              lhs.row.effortLabel == rhs.row.effortLabel,
              lhs.row.statusBadge == rhs.row.statusBadge,
              lhs.row.hostDisplayName == rhs.row.hostDisplayName,
              lhs.row.effectiveProjectRoot == rhs.row.effectiveProjectRoot,
              lhs.row.semanticHandle == rhs.row.semanticHandle,
              lhs.row.avatarStatusDot == rhs.row.avatarStatusDot,
              lhs.row.projectName == rhs.row.projectName,
              lhs.row.projectId == rhs.row.projectId,
              lhs.row.workspaceId == rhs.row.workspaceId,
              lhs.row.conversation.hostId == rhs.row.conversation.hostId,
              lhs.row.conversation.isWorktree == rhs.row.conversation.isWorktree else {
            return false
        }
        let la = lhs.row.conversation.agent
        let ra = rhs.row.conversation.agent
        guard la.agentId == ra.agentId,
              la.title == ra.title,
              la.cwd == ra.cwd,
              la.workspaceId == ra.workspaceId,
              la.parentAgentId == ra.parentAgentId,
              la.provider == ra.provider,
              la.handle == ra.handle,
              la.acpAgentId == ra.acpAgentId,
              la.isPersonalRouter == ra.isPersonalRouter,
              la.isAwaitingPermission == ra.isAwaitingPermission,
              la.statusLabel == ra.statusLabel,
              la.isForegroundRunning == ra.isForegroundRunning,
              la.isAsyncWorkRunning == ra.isAsyncWorkRunning,
              la.isTimerWaiting == ra.isTimerWaiting,
              la.attentionLabel == ra.attentionLabel,
              la.labels["orbit.session_tier"] == ra.labels["orbit.session_tier"] else {
            return false
        }
        if la.provider == .acp {
            if la.labels["orbit.acp_agent_id"] != ra.labels["orbit.acp_agent_id"]
                || la.labels["acp_agent_id"] != ra.labels["acp_agent_id"] {
                return false
            }
        }
        if lhs.section == .searchConversations {
            return OrbitFormatters.relativeUpdatedTime(rfc3339: la.updatedAtRfc3339)
                == OrbitFormatters.relativeUpdatedTime(rfc3339: ra.updatedAtRfc3339)
        }
        return true
    }

    private var softSurfaceFill: Color {
        DrawerLayout.softSurfaceFill(for: palette)
    }

    private var selectedRowFill: Color {
        DrawerLayout.selectedRowFill(for: palette)
    }

    private var resolvedHostLabel: String? {
        let raw = hostCompactLabel ?? row.hostDisplayName
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func displayRightLabel(agent: FfiAgentCard) -> String {
        if section == .searchConversations {
            let running = agent.isForegroundRunning || agent.isAsyncWorkRunning
            return running
                ? OrbitL10n.tr("now")
                : OrbitFormatters.relativeUpdatedTime(rfc3339: agent.updatedAtRfc3339)
        }
        return row.rightLabel == "now" ? OrbitL10n.tr("now") : row.rightLabel
    }

    private func sessionAccessibilityValue(agent: FfiAgentCard, isRunning: Bool, rightText: String) -> String {
        var parts: [String] = []
        if let label = row.statusBadge?.label, !label.isEmpty {
            parts.append(label)
        } else if isRunning {
            parts.append(OrbitL10n.tr("Working"))
        }
        let trimmedModel = row.modelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty && trimmedModel.lowercased() != "default" {
            parts.append(trimmedModel)
        }
        if !isRunning && !rightText.isEmpty {
            parts.append(rightText)
        }
        if row.isUnread {
            parts.append(OrbitL10n.tr("Unread"))
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        if section == .attention {
            attentionRow
        } else {
            sessionRow
        }
    }

    private var attentionRow: some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        let isSelected = row.isSelected
        let rightText = displayRightLabel(agent: agent)
        let statusLabel = row.statusBadge?.label ?? OrbitL10n.tr("Approval required")
        let projectLabel = row.projectName.trimmingCharacters(in: .whitespacesAndNewlines)

        return Button {
            OrbitHaptics.trigger(.selection)
            store.selectAgent(hostId: hostId, agentId: agent.agentId)
        } label: {
            HStack(alignment: .center, spacing: DrawerLayout.iconTitleSpacing) {
                Group {
                    if agent.parentAgentId != nil {
                        CachedSubagentAvatarView(
                            seed: agent.agentId,
                            size: 20,
                            statusDotColor: palette.warning
                        )
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        OrbitProjectTitleHostLayout(spacing: 6) {
                            Text(agent.title.isEmpty ? OrbitL10n.tr("New Conversation") : agent.title)
                                .font(DrawerTypography.rowTitle(isSelected ? .semibold : .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if hasMultipleHosts, let hostName = resolvedHostLabel {
                                Text(hostName)
                                    .font(DrawerTypography.badge())
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(softSurfaceFill, in: Capsule())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }

                        Spacer(minLength: OrbitSpacing.xs)

                        if let goalStatus = activeGoalStatus {
                            Image(systemName: "target")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(
                                    goalStatus == .paused ? palette.warning : palette.fgMuted
                                )
                                .accessibilityLabel(OrbitL10n.tr("Active Goal"))
                        }

                        if !rightText.isEmpty {
                            Text(rightText)
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted.opacity(0.75))
                                .lineLimit(1)
                                .fixedSize()
                                .layoutPriority(2)
                        }
                    }

                    HStack(spacing: 4) {
                        Text(statusLabel)
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)

                        if !projectLabel.isEmpty {
                            Text("·")
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgFaint)
                                .accessibilityHidden(true)

                            Text(projectLabel)
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 8)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            OrbitSidebarRowButtonStyle(
                isSelected: isSelected,
                selectedFill: selectedRowFill,
                restingFill: palette.warning.opacity(palette.isDark ? 0.08 : 0.055),
                strokeColor: isSelected ? palette.warning.opacity(palette.isDark ? 0.36 : 0.28) : nil
            )
        )
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityIdentifier("orbit.drawer.agent.\(agent.agentId)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            conversationContextMenu(hostId: hostId, agent: agent)
        }
    }

    private var sessionRow: some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        let isSelected = row.isSelected
        let isUnread = row.isUnread
        let isRunning = agent.isForegroundRunning || agent.isAsyncWorkRunning
        let isEmphasized = isSelected || isUnread
        let isActiveSignal = isEmphasized || isRunning || agent.isAwaitingPermission || agent.statusLabel == "Error"
        let titleWeight: Font.Weight = isEmphasized ? .semibold : .regular
        let titleColor = isActiveSignal ? palette.fgPrimary : palette.fgPrimary.opacity(0.86)
        // C3: Strictly render subagent animal avatars ONLY for actual child subagents,
        // never for indented regular workspace conversations.
        let isCrewOrSubagent = OrbitWorkspaceNavigationLogic.isSubagentCard(
            parentAgentId: agent.parentAgentId,
            sessionTierLabel: agent.labels["orbit.session_tier"]
        )
        let rightText = displayRightLabel(agent: agent)
        let showContextProject = (section == .pinned || section == .searchConversations) && !row.projectName.isEmpty

        return Button {
            OrbitHaptics.trigger(.selection)
            store.selectAgent(hostId: hostId, agentId: agent.agentId)
        } label: {
            HStack(alignment: .center, spacing: DrawerLayout.iconTitleSpacing) {
                Group {
                    if isCrewOrSubagent {
                        CachedSubagentAvatarView(
                            seed: agent.agentId,
                            size: 20,
                            statusDotColor: avatarStatusDotColor
                        )
                    } else {
                        sessionStatusGutter(agent: agent, isUnread: isUnread, isWorktree: row.conversation.isWorktree)
                    }
                }
                .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)

                OrbitProjectTitleHostLayout(spacing: 6) {
                    Text(agent.title.isEmpty ? OrbitL10n.tr("New Conversation") : agent.title)
                        .font(DrawerTypography.rowTitle(titleWeight))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let handleTag = row.semanticHandle {
                        Text(handleTag)
                            .font(DrawerTypography.badge())
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(softSurfaceFill, in: Capsule())
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if hasMultipleHosts,
                       section == .pinned || section == .searchConversations,
                       let hostName = resolvedHostLabel {
                        Text(hostName)
                            .font(DrawerTypography.badge())
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(softSurfaceFill, in: Capsule())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: OrbitSpacing.xs)

                if row.hasUnsentDraft && !isSelected {
                    Text(OrbitL10n.tr("Draft"))
                        .font(DrawerTypography.badge(.medium))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                        .fixedSize()
                }

                if let goalStatus = activeGoalStatus {
                    Image(systemName: "target")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            goalStatus == .paused ? palette.warning : palette.fgMuted
                        )
                        .accessibilityLabel(OrbitL10n.tr("Active Goal"))
                }

                if showContextProject {
                    Text(row.projectName)
                        .font(DrawerTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 68, alignment: .trailing)
                }

                // Omit trailing "now" while the leading spinner already indicates live execution.
                if !isRunning, !rightText.isEmpty {
                    Text(rightText)
                        .font(DrawerTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.75))
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(2)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading + (isIndented ? DrawerLayout.workspaceChildIndent : 0))
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: isSelected, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityIdentifier("orbit.drawer.agent.\(agent.agentId)")
        .accessibilityValue(sessionAccessibilityValue(agent: agent, isRunning: isRunning, rightText: rightText))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            conversationContextMenu(hostId: hostId, agent: agent)
        }
    }

    private func closeDrawerIfCompact() {
        guard isCompactOverlay else { return }
        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
            store.isDrawerOpen = false
        }
    }

    @ViewBuilder
    private func conversationContextMenu(hostId: String, agent: FfiAgentCard) -> some View {
        let isPinned = row.isPinned
        let isUnread = row.isUnread
        let isSelected = row.isSelected

        if !hostId.isEmpty && !agent.isPersonalRouter {
            Section {
                Button {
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
                    store.organizeProjectWorkspaces(
                        projectRoot: row.effectiveProjectRoot,
                        agentIds: [agent.agentId],
                        autoApply: true,
                        hostId: hostId
                    )
                } label: {
                    Label(OrbitL10n.tr("AI Classify Session"), systemImage: "sparkles")
                }

                Button {
                    store.summarizeAgent(agent.agentId, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("AI Update Summary"), systemImage: "text.badge.star")
                }

                MoveAgentToWorkspaceMenu(
                    store: store,
                    sidebarState: store.sidebarState,
                    hostId: hostId,
                    agentId: agent.agentId,
                    currentWorkspaceId: agent.workspaceId,
                    projectId: row.projectId,
                    projectRoot: row.effectiveProjectRoot,
                    projectName: row.projectName,
                    isCompactOverlay: isCompactOverlay
                )
            }

            Section {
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
                } else if !isSelected {
                    Button {
                        store.markAgentUnread(hostId: hostId, agentId: agent.agentId)
                    } label: {
                        Label(OrbitL10n.tr("Mark Unread"), systemImage: "circle.inset.filled")
                    }
                }
            }
        }

        if !agent.isPersonalRouter {
            let canForkWorktree = row.projectId.flatMap { store.sidebarState.projectsById[$0]?.isGitRepo }
                ?? store.isActiveFolderGitRepo(hostId: hostId, cwd: agent.cwd)
            Section {
                Button {
                    store.startNewSessionDraft(cwd: agent.cwd, provider: agent.provider, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("New Conversation Here"), systemImage: "square.and.pencil")
                }

                Button {
                    store.forkConversationScoped(hostId: hostId, agentId: agent.agentId, worktree: false)
                } label: {
                    Label(OrbitL10n.tr("Fork"), systemImage: "arrow.triangle.branch")
                }

                if canForkWorktree {
                    Button {
                        store.forkConversationScoped(hostId: hostId, agentId: agent.agentId, worktree: true)
                    } label: {
                        Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "folder.badge.plus")
                    }
                }

                if !agent.workspaceId.isEmpty {
                    Button {
                        closeDrawerIfCompact()
                        store.openWorkspaceBoard(workspaceId: agent.workspaceId, hostId: hostId)
                    } label: {
                        Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                    }
                }

                Button {
                    store.openTerminal(inCwd: agent.cwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Terminal"), systemImage: "terminal")
                }

                // C8: Restrict Detach strictly to child subagents (not normal workspace sessions).
                if agent.parentAgentId != nil {
                    Button {
                        store.detachAgent(agent.agentId, hostId: hostId)
                    } label: {
                        Label(OrbitL10n.tr("Detach Subagent"), systemImage: "arrow.up.right.square")
                    }
                }
            }
        }

        Section {
            Button {
                store.copyThreadTranscript(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label(OrbitL10n.tr("Copy Transcript"), systemImage: "doc.on.doc")
            }

            Button {
                closeDrawerIfCompact()
                store.presentSheetSafely(.transcriptExport(hostId: hostId, agentId: agent.agentId))
            } label: {
                Label(OrbitL10n.tr("Export Transcript"), systemImage: "square.and.arrow.up")
            }

            if !agent.isPersonalRouter {
                Button {
                    store.copyPathToClipboard(agent.cwd)
                } label: {
                    Label(OrbitL10n.tr("Copy Path"), systemImage: "square.on.square")
                }
            }

            Button {
                UIPasteboard.general.string = agent.agentId
                store.refreshPasteboardAvailability()
                OrbitHaptics.trigger(.light)
                store.showToast(OrbitL10n.tr("Copied thread ID"))
            } label: {
                Label(OrbitL10n.tr("Copy Thread ID"), systemImage: "number")
            }
        }

        if !agent.isPersonalRouter {
            Section {
                // Archive is reversible (undo toast + Archived Threads sheet), so keep it non-destructive.
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.archiveSession(agent.agentId, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
                }

                Button(role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    onRequestDelete(hostId, agent.agentId, agent.title, agent.provider)
                } label: {
                    Label(OrbitL10n.tr("Delete Permanently"), systemImage: "trash")
                }
            }
        }
    }

    private var avatarStatusDotColor: Color? {
        switch row.avatarStatusDot {
        case .warning: return palette.warning
        case .danger: return palette.danger
        case .running: return palette.direct
        case .unread: return palette.accentSky
        case nil: return nil
        }
    }

    @ViewBuilder
    private func sessionStatusGutter(agent: FfiAgentCard, isUnread: Bool, isWorktree: Bool) -> some View {
        // Strict status gutter priority: Awaiting Permission > Error > Foreground/Async Running (spinner) > Manual Unread > Armed Timer > Unread > Worktree
        if agent.isAwaitingPermission {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.warning)
                .accessibilityHidden(true)
        } else if agent.statusLabel == "Error" {
            Circle()
                .fill(palette.danger)
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        } else if agent.isForegroundRunning || agent.isAsyncWorkRunning {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 11.5, lineWidth: 1.35)
        } else if isUnread && agent.attentionLabel == "manual_unread" {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        } else if agent.isTimerWaiting {
            Image(systemName: "alarm")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted.opacity(0.8))
                .accessibilityHidden(true)
        } else if isUnread {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        } else if isWorktree {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.fgMuted.opacity(0.6))
                .accessibilityHidden(true)
        } else {
            Color.clear
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Conversation Swipe Actions

extension FleetDrawerView {
    @ViewBuilder
    func conversationLeadingSwipeActions(row: OrbitSidebarConversationRow) -> some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        let isPinned = row.isPinned
        let isUnread = row.isUnread
        let isSelected = row.isSelected
        // UIKit swipe action labels render white over tint; avoid near-white palette.primary in dark mode.
        let pinTint = palette.isDark ? Color(hex: "#4A5060") : palette.primary
        let unreadTint = palette.isDark ? Color(hex: "#2563EB") : palette.accentSky

        if !hostId.isEmpty {
            Button {
                store.togglePinThread(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label(
                    OrbitL10n.tr(isPinned ? "Unpin" : "Pin"),
                    systemImage: isPinned ? "pin.slash" : "pin"
                )
            }
            .tint(pinTint)

            if isUnread {
                Button {
                    store.markAgentRead(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Mark Read"), systemImage: "checkmark.bubble")
                }
                .tint(unreadTint)
            } else if !isSelected {
                Button {
                    store.markAgentUnread(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Mark Unread"), systemImage: "circle.inset.filled")
                }
                .tint(unreadTint)
            }
        }
    }

    @ViewBuilder
    func conversationTrailingSwipeActions(row: OrbitSidebarConversationRow) -> some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        if !agent.isPersonalRouter {
            Button {
                OrbitHaptics.trigger(.selection)
                store.archiveSession(agent.agentId, hostId: hostId)
            } label: {
                Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
            }
            .tint(Color(hex: palette.isDark ? "#3A3E4D" : "#5F6477"))
        }
    }
}
