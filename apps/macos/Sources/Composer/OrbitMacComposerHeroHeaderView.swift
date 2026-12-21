import AppKit
import Foundation
import SwiftUI

// MARK: - Shared Sheet-Anchored NSOpenPanel Presenter

@MainActor
enum OrbitMacOpenPanelPresenter {
    static func topSheetAnchorWindow() -> NSWindow? {
        guard var anchor = NSApp?.keyWindow ?? NSApp?.mainWindow else {
            return nil
        }
        var hops = 0
        while let attached = anchor.attachedSheet, hops < 8 {
            anchor = attached
            hops += 1
        }
        return anchor
    }

    static func present(
        _ panel: NSOpenPanel,
        onChosen: @escaping @MainActor ([URL]) -> Void
    ) {
        if let hostWindow = topSheetAnchorWindow(), hostWindow.isVisible {
            panel.beginSheetModal(for: hostWindow) { response in
                guard response == .OK, !panel.urls.isEmpty else { return }
                let urls = panel.urls
                Task { @MainActor in
                    onChosen(urls)
                }
            }
        } else if panel.runModal() == .OK, !panel.urls.isEmpty {
            onChosen(panel.urls)
        }
    }
}

// MARK: - Hero Launchpad Header (Host, Project, Curated Group & Worktree/Local)

public struct OrbitMacComposerHeroHeaderView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State var isProjectPopoverOpen: Bool = false
    @State var isWorktreePopoverOpen: Bool = false
    @State var isBranchPopoverOpen: Bool = false
    @State var projectSearchQuery: String = ""
    @State var branchSearchQuery: String = ""
    @State var newBranchDraft: String = ""
    @State var isLoadingBranches: Bool = false
    @State var isSwitchingBranch: Bool = false

    public init(store: OrbitMacAppStore, preferences: OrbitMacWindowPreferences) {
        self.store = store
        self.preferences = preferences
    }

    struct HeroProjectOption: Identifiable, OrbitFilterableProject, Equatable {
        let id: String
        let hostId: String
        let name: String
        let path: String
        let directories: [String]
        let branch: String?
        let isSidebarProject: Bool
        let sidebarRank: Int
    }

    struct ResolvedGitEnvironment {
        let isDirectGitRepo: Bool
        let rootBranch: String?
        let nestedGitRepos: [FfiNestedGitRepo]
        let selectedNestedRepo: FfiNestedGitRepo?
        let effectiveUsingWorktree: Bool

        var canUseWorktree: Bool {
            isDirectGitRepo || !nestedGitRepos.isEmpty
        }

        var activeBranch: String? {
            selectedNestedRepo?.gitBranch ?? rootBranch
        }

        /// Returns the repository path whose checked-out branch can be inspected/switched from
        /// the new-conversation Composer bar (direct repo, or selected nested repo inside a folder).
        func branchTargetRepoPath(defaultCwd: String) -> String? {
            if let nested = selectedNestedRepo {
                return nested.path
            }
            if isDirectGitRepo && !defaultCwd.isEmpty && defaultCwd != "~" {
                return defaultCwd
            }
            return nil
        }
    }

    public var body: some View {
        if !store.isDraftNewSession {
            EmptyView()
        } else {
            let palette = preferences.resolvedPalette(for: colorScheme)
            let activeHostId = store.activeComposerHostId ?? ""
            let activeHost = store.fleet.hosts.first(where: { $0.hostId == activeHostId })
            let hostDetail = store.fleet.hostDetailsById[activeHostId]
            let cleanSelectedCwd = OrbitProjectMatcher.normalizeProjectPath(store.draftCwd)
            let heroProjects = buildHeroProjects(hostId: activeHostId, cleanSelectedCwd: cleanSelectedCwd, hostDetail: hostDetail)
            let activeProject = heroProjects.first(where: {
                $0.hostId == activeHostId && matchesDirectories($0.directories, cwd: cleanSelectedCwd)
            })
            let activeProjectLabel = activeProject?.name ?? OrbitProjectMatcher.basenameOfProjectPath(cleanSelectedCwd)
            let curatedWorkspaces = resolveCuratedWorkspaces(hostId: activeHostId, cleanSelectedCwd: cleanSelectedCwd)
            let selectedWorkspace = store.composerParity.draftWorkspaceId.flatMap { wsId in
                curatedWorkspaces.first(where: { $0.workspaceId == wsId })
            }
            let gitInfo = resolveGitEnvironment(
                hostId: activeHostId,
                cleanSelectedCwd: cleanSelectedCwd,
                hostDetail: hostDetail,
                activeProject: activeProject
            )

            HStack(spacing: 6) {
                // Left Cluster: [Host?] [Project] [/ Group?]
                // Draft Agent Profiles live canonically inside the Model & Effort Picker (zero duplication).
                HStack(spacing: 4) {
                    if store.fleet.hosts.count > 1 {
                        hostPickerMenu(
                            activeHostId: activeHostId,
                            activeHost: activeHost,
                            palette: palette
                        )
                    }

                    projectPickerButton(
                        activeHostId: activeHostId,
                        activeHost: activeHost,
                        activeProjectLabel: activeProjectLabel,
                        cleanSelectedCwd: cleanSelectedCwd,
                        heroProjects: heroProjects,
                        palette: palette
                    )

                    if !curatedWorkspaces.isEmpty || selectedWorkspace != nil {
                        Text("/")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(palette.fgFaint.opacity(0.6))
                            .padding(.horizontal, 1)

                        curatedWorkspaceMenu(
                            workspaces: curatedWorkspaces,
                            selectedWorkspace: selectedWorkspace,
                            palette: palette
                        )
                    }
                }

                Spacer(minLength: 8)

                // Right Cluster: [Local / Worktree] [Branch Switcher] (Raycast Agents + Codex parity)
                HStack(spacing: 4) {
                    worktreePickerControl(
                        gitInfo: gitInfo,
                        palette: palette
                    )

                    if let branchRepoPath = gitInfo.branchTargetRepoPath(defaultCwd: cleanSelectedCwd) {
                        branchPickerControl(
                            hostId: activeHostId,
                            repoPath: branchRepoPath,
                            gitInfo: gitInfo,
                            palette: palette
                        )
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
            .environment(\.orbitPalette, palette)
            .task(id: "\(activeHostId)::\(cleanSelectedCwd)") {
                store.inspectDraftGitReposIfNeeded(
                    hostId: activeHostId,
                    path: cleanSelectedCwd,
                    extraDirs: activeProject?.directories ?? []
                )
            }
        }
    }

    // MARK: - Host Picker

    private func hostPickerMenu(
        activeHostId: String,
        activeHost: FfiHostCard?,
        palette: OrbitPalette
    ) -> some View {
        let isOnline = activeHost?.connectionState == .onlineDirect || activeHost?.connectionState == .onlineRelay
        return Menu {
            ForEach(store.fleet.hosts, id: \.hostId) { host in
                let hostOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                Button {
                    store.selectDraftHost(host.hostId, preserveDraftText: true)
                } label: {
                    HStack {
                        Text(host.displayName)
                        if !hostOnline {
                            Text("(\(OrbitL10n.tr("Offline")))")
                        }
                        if host.hostId == activeHostId {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            Divider()
            Button {
                store.ui.settingsHostId = store.activeComposerHostId
                store.requestedSettingsSection = .hosts
                store.onOpenSettingsRequested?(.hosts)
            } label: {
                Label(OrbitL10n.tr("Manage Hosts…"), systemImage: "server.rack")
            }
        } label: {
            OrbitHeroPillChrome {
                Circle()
                    .fill(isOnline ? palette.direct : palette.fgFaint)
                    .frame(width: 6, height: 6)
                Text(activeHost?.displayName ?? OrbitL10n.tr("Host"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: 132, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .orbitPointingHandCursor()
        .help(OrbitL10n.tr("Select target host for new session"))
    }

    // MARK: - Project Picker Popover (Searchable when >= 6 projects)

    private func projectPickerButton(
        activeHostId: String,
        activeHost: FfiHostCard?,
        activeProjectLabel: String,
        cleanSelectedCwd: String,
        heroProjects: [HeroProjectOption],
        palette: OrbitPalette
    ) -> some View {
        Button {
            isProjectPopoverOpen.toggle()
        } label: {
            OrbitHeroPillChrome {
                Image(systemName: "folder")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Text(activeProjectLabel)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: 176, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .orbitPointingHandCursor()
        .help(OrbitProjectMatcher.formatTildeProjectPath(cleanSelectedCwd))
        .popover(isPresented: $isProjectPopoverOpen, arrowEdge: .bottom) {
            projectPickerPopoverContent(
                activeHostId: activeHostId,
                activeHost: activeHost,
                cleanSelectedCwd: cleanSelectedCwd,
                heroProjects: heroProjects,
                palette: palette
            )
            .environment(\.orbitPalette, palette)
        }
        .onChange(of: isProjectPopoverOpen) { _, open in
            if !open {
                projectSearchQuery = ""
            }
        }
    }

    private func projectPickerPopoverContent(
        activeHostId: String,
        activeHost: FfiHostCard?,
        cleanSelectedCwd: String,
        heroProjects: [HeroProjectOption],
        palette: OrbitPalette
    ) -> some View {
        let trimmedQuery = projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasQuery = !trimmedQuery.isEmpty
        let isPathQuery = OrbitProjectMatcher.isPathProjectQuery(trimmedQuery)
        let filtered = hasQuery
            ? OrbitProjectMatcher.filterAndRankProjects(heroProjects, query: trimmedQuery)
            : heroProjects
        let activeSection = hasQuery ? [] : filtered.filter(\.isSidebarProject)
        let otherSection = hasQuery ? [] : filtered.filter { !$0.isSidebarProject }
        let duplicateNames = computeDuplicateProjectNames(heroProjects)

        return VStack(alignment: .leading, spacing: 4) {
            if heroProjects.count >= 6 {
                OrbitHeroPopoverSearchField(
                    placeholder: OrbitL10n.tr("Filter projects…"),
                    text: $projectSearchQuery,
                    onSubmit: {
                        if let first = filtered.first {
                            store.selectDraftProject(hostId: first.hostId, cwd: first.path)
                            isProjectPopoverOpen = false
                        }
                    }
                )
            }

            if filtered.isEmpty {
                Text(OrbitL10n.tr("No matching projects"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            } else {
                OrbitPopoverAdaptiveList(
                    itemCount: filtered.count,
                    maxVisibleItems: 8,
                    maxHeight: 260
                ) {
                    if hasQuery {
                        ForEach(filtered) { proj in
                            projectRow(
                                proj: proj,
                                isActive: proj.hostId == activeHostId && matchesDirectories(proj.directories, cwd: cleanSelectedCwd),
                                showParentDir: isPathQuery || duplicateNames.contains(proj.name.lowercased()),
                                palette: palette
                            )
                        }
                    } else {
                        ForEach(activeSection) { proj in
                            projectRow(
                                proj: proj,
                                isActive: proj.hostId == activeHostId && matchesDirectories(proj.directories, cwd: cleanSelectedCwd),
                                showParentDir: duplicateNames.contains(proj.name.lowercased()),
                                palette: palette
                            )
                        }
                        if !activeSection.isEmpty && !otherSection.isEmpty {
                            OrbitHeroPopoverDivider()
                                .padding(.vertical, 3)
                            Text(OrbitL10n.tr("Other Folders"))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 9)
                                .padding(.top, 2)
                                .padding(.bottom, 1)
                        }
                        ForEach(otherSection) { proj in
                            projectRow(
                                proj: proj,
                                isActive: proj.hostId == activeHostId && matchesDirectories(proj.directories, cwd: cleanSelectedCwd),
                                showParentDir: duplicateNames.contains(proj.name.lowercased()),
                                palette: palette
                            )
                        }
                    }
                }
            }

            OrbitHeroPopoverDivider()

            OrbitHeroHoverActionRow(isSelected: false, cornerRadius: 8) {
                isProjectPopoverOpen = false
                addFolderForHost(hostId: activeHostId, hostCard: activeHost)
            } content: { _ in
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 15)
                    Text(OrbitL10n.tr("Add Folder…"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
            }
        }
        .padding(6)
        .frame(width: 268)
    }

    private func projectRow(
        proj: HeroProjectOption,
        isActive: Bool,
        showParentDir: Bool,
        palette: OrbitPalette
    ) -> some View {
        OrbitHeroHoverActionRow(
            isSelected: isActive,
            cornerRadius: 8,
            tooltip: OrbitProjectMatcher.formatTildeProjectPath(proj.path)
        ) {
            store.selectDraftProject(hostId: proj.hostId, cwd: proj.path)
            isProjectPopoverOpen = false
        } content: { _ in
            HStack(spacing: 8) {
                Image(systemName: isActive ? "folder.fill" : "folder")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isActive ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 15)

                Text(proj.name)
                    .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .layoutPriority(1)

                if showParentDir {
                    Text(OrbitMacComposerParityLogic.compactParentDirectory(proj.path))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                }

                Spacer(minLength: 6)

                if let branch = proj.branch, !branch.isEmpty {
                    Text(branch)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .frame(maxWidth: 74, alignment: .trailing)
                }

                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
        }
    }

    private func addFolderForHost(hostId: String, hostCard: FfiHostCard?) {
        let isLocal = hostCard?.isLocal ?? true
        if !isLocal, !hostId.isEmpty {
            store.remoteFolderPickerHostId = hostId
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = OrbitL10n.tr("Add Folder")
        let capturedHostId = hostId.isEmpty ? (store.activeComposerHostId ?? "") : hostId
        OrbitMacOpenPanelPresenter.present(panel) { urls in
            guard let url = urls.first else { return }
            let selectedPath = url.path
            guard !selectedPath.isEmpty else { return }
            let resolvedHostId = capturedHostId.isEmpty ? (store.activeComposerHostId ?? "") : capturedHostId
            store.selectDraftProject(hostId: resolvedHostId, cwd: selectedPath)
            if !resolvedHostId.isEmpty {
                Task { @MainActor in
                    await store.addProjectDirectory(hostId: resolvedHostId, directory: selectedPath)
                }
            }
        }
    }

    // MARK: - Curated Workspace Group Picker

    private func curatedWorkspaceMenu(
        workspaces: [FfiSidebarWorkspaceGroup],
        selectedWorkspace: FfiSidebarWorkspaceGroup?,
        palette: OrbitPalette
    ) -> some View {
        Menu {
            Button {
                store.setDraftWorkspaceGroup(nil)
            } label: {
                HStack {
                    Text(OrbitL10n.tr("None"))
                    if selectedWorkspace == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }
            if !workspaces.isEmpty {
                Divider()
                ForEach(workspaces, id: \.workspaceId) { ws in
                    Button {
                        store.setDraftWorkspaceGroup(ws.workspaceId)
                    } label: {
                        HStack {
                            Text("\(ws.title) (\(ws.peerCount))")
                            if selectedWorkspace?.workspaceId == ws.workspaceId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            OrbitHeroPillChrome {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selectedWorkspace != nil ? palette.fgPrimary : palette.fgMuted)
                Text(selectedWorkspace?.title ?? OrbitL10n.tr("Group"))
                    .font(.system(size: 12, weight: selectedWorkspace != nil ? .medium : .regular))
                    .foregroundStyle(selectedWorkspace != nil ? palette.fgPrimary : palette.fgMuted)
                    .lineLimit(1)
                    .frame(maxWidth: 132, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .orbitPointingHandCursor()
        .help(OrbitL10n.tr("Assign new session to a curated workspace group"))
    }
}
