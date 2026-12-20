import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: - 5. Workspace Session Directory Popover (`⌘E`)

public struct OrbitMacWorkspaceDirectoryPopover: View {
    @Bindable var store: OrbitMacAppStore
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var filterText: String = ""
    @State private var isShowingCollaboratorForm: Bool = false
    @State private var collaboratorPrompt: String = ""
    @State private var selectedPreset: CollaboratorPreset = .codeReviewer

    private enum CollaboratorPreset: String, CaseIterable, Identifiable {
        case codeReviewer
        case parallelWorker
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .codeReviewer: return OrbitL10n.tr("Code Reviewer")
            case .parallelWorker: return OrbitL10n.tr("Parallel Worker")
            case .custom: return OrbitL10n.tr("Custom Task")
            }
        }

        var defaultPrompt: String {
            switch self {
            case .codeReviewer:
                return "Review recent changes in this workspace for regressions, edge cases, and test gaps."
            case .parallelWorker:
                return "Coordinate via BOARD.md and tackle the next independent work item in parallel."
            case .custom:
                return ""
            }
        }
    }

    public init(store: OrbitMacAppStore, onDismiss: @escaping () -> Void) {
        self.store = store
        self.onDismiss = onDismiss
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var activeWorkspaceGroup: FfiSidebarWorkspaceGroup? {
        guard let scope = store.activeScope,
              let wsId = store.activeWorkspaceId,
              !wsId.isEmpty,
              let sidebar = store.fleet.sidebar else {
            return nil
        }
        for project in sidebar.projects where project.hostId == scope.hostId {
            if let found = project.workspaces.first(where: { $0.workspaceId == wsId }) {
                return found
            }
        }
        return nil
    }

    private var otherCuratedWorkspaces: [(hostId: String, workspace: FfiSidebarWorkspaceGroup)] {
        guard let sidebar = store.fleet.sidebar else { return [] }
        let currentWsId = store.activeWorkspaceId
        var out: [(String, FfiSidebarWorkspaceGroup)] = []
        for project in sidebar.projects {
            for ws in project.workspaces where ws.isCurated && ws.workspaceId != currentWsId {
                out.append((project.hostId, ws))
            }
        }
        return Array(out.prefix(5))
    }

    private var filteredPeers: [FfiSidebarConversation] {
        let peers = store.activeWorkspacePeerConversations()
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return peers }
        return peers.compactMap { conv -> (FfiSidebarConversation, Int)? in
            let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: conv.agent.title,
                handle: conv.agent.handle,
                fallback: conv.agent.agentId
            )
            let haystack = "\(title) \(conv.agent.handle ?? "") \(conv.agent.statusLabel) \(conv.agent.worktreeBranch ?? "")"
            guard let match = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: haystack) else { return nil }
            return (conv, match.score)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    private var unresolvedConflictFile: String? {
        guard let hostId = store.activeScope?.hostId,
              let wsId = store.activeWorkspaceId,
              let events = store.fleet.hostDetailsById[hostId]?.workspaceEvents[wsId] else {
            return nil
        }
        let sorted = events.sorted { $0.seq < $1.seq }
        var unresolved: [String] = []
        for ev in sorted {
            let file = ev.filePath ?? ""
            if ev.kind == .conflictWarning {
                if !file.isEmpty && !unresolved.contains(file) {
                    unresolved.append(file)
                }
            } else if ev.kind == .conflictResolved {
                if file.isEmpty {
                    unresolved.removeAll()
                } else {
                    unresolved.removeAll { $0 == file }
                }
            }
        }
        return unresolved.last
    }

    public var body: some View {
        let pal = palette
        let ws = activeWorkspaceGroup
        let peers = filteredPeers
        let directoryShortcut = store.shortcuts.effectiveChord(for: .openWorkspaceDirectory).macDisplayString

        VStack(spacing: 0) {
            // Header
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ws?.title.isEmpty == false ? (ws?.title ?? "") : OrbitL10n.tr("Workspace Directory"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if let branch = ws?.gitBranch ?? store.activeBranch, !branch.isEmpty {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 10))
                                Text(branch)
                                    .font(.system(size: 11, design: .monospaced))
                            }
                            .foregroundStyle(pal.fgMuted)
                        }
                        Text(OrbitL10n.fmt("%d peer(s)", max(peers.count, Int(ws?.peerCount ?? 0))))
                            .font(.system(size: 11))
                            .foregroundStyle(pal.fgFaint)
                    }
                }

                Spacer(minLength: 6)

                OrbitMacPillButton(title: OrbitL10n.tr("Board"), systemImage: "list.clipboard") {
                    store.openInspectorTab(.board, title: OrbitL10n.tr("Board"))
                    onDismiss()
                }

                OrbitMacPillButton(title: OrbitL10n.tr("Review"), systemImage: "arrow.left.arrow.right.square") {
                    store.openInspectorTab(.review, title: OrbitL10n.tr("Review"))
                    onDismiss()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            OrbitMacHairline()

            // File conflict warning strip (if any)
            if ws?.hasConflict == true || unresolvedConflictFile != nil,
               let hostId = store.activeScope?.hostId,
               let wsId = store.activeWorkspaceId {
                OrbitMacContextBanner(
                    icon: "exclamationmark.triangle.fill",
                    tint: pal.warning,
                    title: OrbitL10n.tr("Workspace file conflict"),
                    subtitle: unresolvedConflictFile.map { OrbitPathLogic.basename($0) },
                    actionTitle: OrbitL10n.tr("Resolve"),
                    onAction: {
                        store.resolveWorkspaceConflict(
                            hostId: hostId,
                            workspaceId: wsId,
                            filePath: unresolvedConflictFile,
                            resolution: "resolved_by_user"
                        )
                    }
                )
            }

            if isShowingCollaboratorForm {
                collaboratorSpawnForm(palette: pal)
            } else {
                // Filter input
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(pal.fgMuted)
                    TextField(OrbitL10n.tr("Filter workspace peers…"), text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    if !filterText.isEmpty {
                        Button {
                            filterText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(pal.fgFaint)
                        }
                        .buttonStyle(OrbitMacTactilePlainButtonStyle())
                        .orbitPointingHandCursor()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(pal.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(pal.hairline, lineWidth: 0.5))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if peers.isEmpty {
                            Text(OrbitL10n.tr("No peers in this workspace yet"))
                                .font(.system(size: 12))
                                .foregroundStyle(pal.fgMuted)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 24)
                        } else {
                            ForEach(peers) { conv in
                                let isSelected = store.activeScope?.hostId == conv.hostId
                                    && store.activeScope?.agentId == conv.agent.agentId
                                OrbitMacAgentListItem(
                                    agent: conv.agent,
                                    hostName: nil,
                                    isSelected: isSelected,
                                    onSelect: {
                                        store.selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                                        onDismiss()
                                    }
                                )
                                .equatable()
                            }
                        }

                        if !otherCuratedWorkspaces.isEmpty {
                            OrbitMacHairline()
                                .padding(.vertical, 6)
                            Text(OrbitL10n.tr("OTHER WORKSPACES"))
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.5)
                                .foregroundStyle(pal.fgFaint)
                                .padding(.horizontal, 8)

                            ForEach(otherCuratedWorkspaces, id: \.workspace.workspaceId) { entry in
                                OrbitMacOtherWorkspaceRowView(
                                    workspace: entry.workspace,
                                    palette: pal,
                                    onSelect: {
                                        store.selectCuratedWorkspacePrimarySession(hostId: entry.hostId, workspace: entry.workspace)
                                        onDismiss()
                                    }
                                )
                                .equatable()
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
            }

            OrbitMacHairline()

            // Footer
            HStack {
                if isShowingCollaboratorForm {
                    OrbitMacPillButton(title: OrbitL10n.tr("Back")) {
                        isShowingCollaboratorForm = false
                    }
                    Spacer()
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Spawn Peer"),
                        systemImage: "person.badge.plus",
                        isProminent: true
                    ) {
                        spawnCollaborator()
                    }
                } else {
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Add Collaborator"),
                        systemImage: "person.badge.plus",
                        isProminent: true
                    ) {
                        collaboratorPrompt = selectedPreset.defaultPrompt
                        isShowingCollaboratorForm = true
                    }
                    .disabled(store.activeWorkspaceId == nil || store.activeScope == nil)

                    Spacer()

                    if !directoryShortcut.isEmpty {
                        OrbitMacKbdBadge(directoryShortcut, compact: true)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: 390, height: 430)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
    }

    private func collaboratorSpawnForm(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Spawn Workspace Peer"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Picker("", selection: $selectedPreset) {
                ForEach(CollaboratorPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: selectedPreset) { _, next in
                if !next.defaultPrompt.isEmpty {
                    collaboratorPrompt = next.defaultPrompt
                }
            }

            Text(OrbitL10n.tr("Initial Mission Prompt (optional)"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            TextEditor(text: $collaboratorPrompt)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 110, maxHeight: 160)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))

            Spacer()
        }
        .padding(14)
    }

    private func spawnCollaborator() {
        guard let hostId = store.activeScope?.hostId,
              let wsId = store.activeWorkspaceId,
              !wsId.isEmpty else {
            store.showToast(OrbitL10n.tr("Open a workspace conversation first"), style: .info)
            return
        }
        let prompt = collaboratorPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        store.spawnWorkspacePeer(
            hostId: hostId,
            workspaceId: wsId,
            cwd: store.activeCwd,
            provider: nil,
            initialPrompt: prompt
        )
        onDismiss()
    }
}

private struct OrbitMacOtherWorkspaceRowView: View, Equatable {
    let workspace: FfiSidebarWorkspaceGroup
    let palette: OrbitPalette
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace == rhs.workspace && lhs.palette == rhs.palette
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Image(systemName: workspace.isWorktree ? "arrow.triangle.branch" : "rectangle.stack")
                    .font(.system(size: 12))
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                Text(workspace.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer()
                if workspace.runningCount > 0 {
                    Circle().fill(palette.direct).frame(width: 6, height: 6)
                }
                Text("\(workspace.peerCount)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered ? palette.subtleFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
    }
}

// MARK: - 6. Subagent Crew Mini-Dock (Floating Liquid Glass Active Crew Strip)

public struct OrbitMacSubagentCrewMiniDock: View {
    @Bindable var store: OrbitMacAppStore
    let onSelectSubagent: (String, String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseActive: Bool = false

    public init(
        store: OrbitMacAppStore,
        onSelectSubagent: @escaping (String, String) -> Void
    ) {
        self.store = store
        self.onSelectSubagent = onSelectSubagent
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var isOverviewVisible: Bool {
        if store.stageCanDockOverview {
            return store.windowPreferences?.isOverviewPanelOpen ?? false
        }
        return store.isOverviewPopoverOpen
    }

    private var allSubagents: [OrbitOverviewSubagentItem] {
        guard !isOverviewVisible,
              store.workspacePanel == .conversation,
              !store.isDraftNewSession,
              let scope = store.activeScope else {
            return []
        }
        let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
        let insightsSubagents = store.activeStageStore?.insights?.subagents ?? []
        return OrbitMacStageOverviewLogic.collectSubagents(
            hostId: scope.hostId,
            parentAgentId: scope.agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: insightsSubagents
        )
    }

    public var body: some View {
        let pal = palette
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible
        let shouldPulse = !reduceMotion && isAppVisible
        let all = allSubagents
        let active = all.filter(\.isActive)
        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(all)

        Group {
            if !active.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(active) { item in
                            let dotColor: Color = item.status == .awaitingPermission ? pal.warning : pal.direct
                            Button {
                                onSelectSubagent(item.hostId, item.childAgentId ?? item.id)
                            } label: {
                                HStack(spacing: 6) {
                                    OrbitSubagentAvatarView(
                                        seed: item.avatarSeed,
                                        size: 20,
                                        assetOverride: avatarsById[item.id],
                                        status: item.avatarStatus
                                    )
                                    Text(item.title)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                        .lineLimit(1)
                                        .frame(maxWidth: 130, alignment: .leading)

                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 6, height: 6)
                                        .opacity(!shouldPulse ? 1.0 : (pulseActive ? 1.0 : 0.35))
                                }
                                .padding(.leading, 5)
                                .padding(.trailing, 9)
                                .padding(.vertical, 4)
                                .background(pal.subtleFill, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(
                                        item.status == .awaitingPermission
                                            ? pal.warning.opacity(0.45)
                                            : pal.hairline,
                                        lineWidth: 0.5
                                    )
                                )
                            }
                            .buttonStyle(OrbitMacTactilePlainButtonStyle())
                            .orbitPointingHandCursor()
                            .help(item.role.isEmpty ? item.title : "\(item.title) — \(item.role)")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .orbitLiquidGlassSurface(cornerRadius: 18, interactive: true)
                .frame(maxWidth: 520)
                .task(id: shouldPulse) {
                    var resetTx = Transaction()
                    resetTx.disablesAnimations = true
                    withTransaction(resetTx) {
                        pulseActive = false
                    }
                    guard shouldPulse else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                        pulseActive = true
                    }
                }
                .onDisappear {
                    var resetTx = Transaction()
                    resetTx.disablesAnimations = true
                    withTransaction(resetTx) {
                        pulseActive = false
                    }
                }
            }
        }
        .environment(\.orbitPalette, pal)
    }
}
