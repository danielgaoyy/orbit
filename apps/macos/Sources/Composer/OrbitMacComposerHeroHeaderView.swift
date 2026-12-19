import AppKit
import Foundation
import SwiftUI

// MARK: - Hero Launchpad Header (Host, Project, Curated Group, Agent Profile & Worktree/Local)

public struct OrbitMacComposerHeroHeaderView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State private var isProjectPopoverOpen: Bool = false
    @State private var isWorktreePopoverOpen: Bool = false
    @State private var projectSearchQuery: String = ""
    @State private var customBranchDraft: String = ""

    public init(store: OrbitMacAppStore, preferences: OrbitMacWindowPreferences) {
        self.store = store
        self.preferences = preferences
    }

    private struct HeroProjectOption: Identifiable, OrbitFilterableProject, Equatable {
        let id: String
        let hostId: String
        let name: String
        let path: String
        let directories: [String]
        let branch: String?
        let isSidebarProject: Bool
        let sidebarRank: Int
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
            let profiles = store.activeHostProfiles
            let selectedProfile = store.composerParity.draftProfileId.flatMap { pid in
                profiles.first(where: { $0.profileId == pid })
            }

            HStack(spacing: 6) {
                // Left Cluster: [Host?] [Project] [/ Group?] [Profile?]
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

                    if !profiles.isEmpty || selectedProfile != nil {
                        profilePickerMenu(
                            profiles: profiles,
                            selectedProfile: selectedProfile,
                            palette: palette
                        )
                    }
                }

                Spacer(minLength: 8)

                // Right Cluster: [Local / Worktree (+ Nested Git Repos)]
                worktreePickerControl(
                    gitInfo: gitInfo,
                    palette: palette
                )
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
            Section(OrbitL10n.tr("Target Host")) {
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
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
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
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Text(activeProjectLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: 176, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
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

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Projects"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                if store.fleet.hosts.count > 1, let host = activeHost {
                    let online = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                    HStack(spacing: 4) {
                        Circle()
                            .fill(online ? palette.direct : palette.fgFaint)
                            .frame(width: 5.5, height: 5.5)
                        Text(host.displayName)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            if heroProjects.count >= 6 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)
                    TextField(OrbitL10n.tr("Filter projects…"), text: $projectSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgPrimary)
                        .onSubmit {
                            if let first = filtered.first {
                                store.selectDraftProject(hostId: first.hostId, cwd: first.path)
                                isProjectPopoverOpen = false
                            }
                        }
                    if !projectSearchQuery.isEmpty {
                        Button {
                            projectSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }

            if filtered.isEmpty {
                Text(OrbitL10n.tr("No matching projects"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 2) {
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
                                OrbitMacHairline()
                                    .padding(.vertical, 5)
                                    .padding(.horizontal, 4)
                                Text(OrbitL10n.tr("Other Folders"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.fgFaint)
                                    .padding(.horizontal, 8)
                                    .padding(.bottom, 2)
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
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 264)
            }

            OrbitMacHairline()
                .padding(.top, 4)

            Button {
                isProjectPopoverOpen = false
                addFolderForHost(hostId: activeHostId, hostCard: activeHost)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Add Folder…"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: 296)
    }

    private func projectRow(
        proj: HeroProjectOption,
        isActive: Bool,
        showParentDir: Bool,
        palette: OrbitPalette
    ) -> some View {
        Button {
            store.selectDraftProject(hostId: proj.hostId, cwd: proj.path)
            isProjectPopoverOpen = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isActive ? "folder.fill" : "folder")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isActive ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 15)

                VStack(alignment: .leading, spacing: 1) {
                    Text(proj.name)
                        .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if showParentDir {
                        Text(OrbitMacComposerParityLogic.compactParentDirectory(proj.path))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 6)

                if let branch = proj.branch, !branch.isEmpty {
                    Text(branch)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .frame(maxWidth: 78, alignment: .trailing)
                }

                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive ? palette.activeRowFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(OrbitProjectMatcher.formatTildeProjectPath(proj.path))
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
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let selectedPath = url.path
        guard !selectedPath.isEmpty else { return }
        let resolvedHostId = hostId.isEmpty ? (store.activeComposerHostId ?? "") : hostId
        store.selectDraftProject(hostId: resolvedHostId, cwd: selectedPath)
        if !resolvedHostId.isEmpty {
            Task { @MainActor in
                await store.addProjectDirectory(hostId: resolvedHostId, directory: selectedPath)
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
            Section(OrbitL10n.tr("Workspace Group")) {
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
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("Assign new session to a curated workspace group"))
    }

    // MARK: - Agent Profile Picker

    private func profilePickerMenu(
        profiles: [OrbitMacAgentProfileSummary],
        selectedProfile: OrbitMacAgentProfileSummary?,
        palette: OrbitPalette
    ) -> some View {
        Menu {
            Section(OrbitL10n.tr("Agent Profile")) {
                Button {
                    store.selectComposerProfile(nil)
                } label: {
                    HStack {
                        Text(OrbitL10n.tr("Default"))
                        if selectedProfile == nil {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                if !profiles.isEmpty {
                    Divider()
                    ForEach(profiles) { profile in
                        Button {
                            store.selectComposerProfile(profile.profileId)
                        } label: {
                            HStack {
                                Text(profile.name)
                                if selectedProfile?.profileId == profile.profileId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            OrbitHeroPillChrome {
                Image(systemName: "person.crop.rectangle.stack")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selectedProfile != nil ? palette.fgPrimary : palette.fgMuted)
                Text(selectedProfile?.name ?? OrbitL10n.tr("Profile"))
                    .font(.system(size: 12, weight: selectedProfile != nil ? .medium : .regular))
                    .foregroundStyle(selectedProfile != nil ? palette.fgPrimary : palette.fgMuted)
                    .lineLimit(1)
                    .frame(maxWidth: 124, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("Apply a saved Agent Profile preset"))
    }

    // MARK: - Execution Environment (Local vs Worktree + Nested Git Repos)

    private struct ResolvedGitEnvironment {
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
    }

    @ViewBuilder
    private func worktreePickerControl(
        gitInfo: ResolvedGitEnvironment,
        palette: OrbitPalette
    ) -> some View {
        if !gitInfo.canUseWorktree {
            HStack(spacing: 5) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgFaint)
                Text(OrbitL10n.tr("Local"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .help(OrbitL10n.tr("Selected folder is not a Git repository"))
        } else {
            let labelText: String = {
                if gitInfo.effectiveUsingWorktree {
                    if let nested = gitInfo.selectedNestedRepo, !gitInfo.isDirectGitRepo {
                        return "\(OrbitL10n.tr("Worktree")) · \(nested.name)"
                    }
                    let branch = store.composerParity.draftWorktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !branch.isEmpty {
                        return "\(OrbitL10n.tr("Worktree")) · \(branch)"
                    }
                    return OrbitL10n.tr("Worktree")
                }
                return OrbitL10n.tr("Local")
            }()

            Button {
                customBranchDraft = store.composerParity.draftWorktreeBranch
                isWorktreePopoverOpen.toggle()
            } label: {
                OrbitHeroPillChrome {
                    Image(systemName: gitInfo.effectiveUsingWorktree ? "arrow.triangle.branch" : "laptopcomputer")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(gitInfo.effectiveUsingWorktree ? palette.fgPrimary : palette.fgMuted)
                    Text(labelText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(gitInfo.effectiveUsingWorktree ? palette.fgPrimary : palette.fgSecondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.fgFaint)
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $isWorktreePopoverOpen, arrowEdge: .bottom) {
                worktreePopoverContent(gitInfo: gitInfo, palette: palette)
                    .environment(\.orbitPalette, palette)
            }
        }
    }

    private func worktreePopoverContent(
        gitInfo: ResolvedGitEnvironment,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(OrbitL10n.tr("Execution Environment"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 10)
                .padding(.top, 8)

            // Local option
            Button {
                store.setDraftWorktreeConfig(useWorktree: false, repoPath: nil, branch: "")
                customBranchDraft = ""
                isWorktreePopoverOpen = false
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(!gitInfo.effectiveUsingWorktree ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 16)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Local"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                        if let branch = gitInfo.rootBranch, !branch.isEmpty {
                            Text("\(OrbitL10n.tr("Edit directly on")) \(branch)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        } else {
                            Text(OrbitL10n.tr("Work directly in folder"))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    Spacer(minLength: 6)
                    if !gitInfo.effectiveUsingWorktree {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(!gitInfo.effectiveUsingWorktree ? palette.activeRowFill : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Direct Git Worktree option
            if gitInfo.isDirectGitRepo {
                let isDirectWorktreeActive = gitInfo.effectiveUsingWorktree && gitInfo.selectedNestedRepo == nil
                Button {
                    store.setDraftWorktreeConfig(
                        useWorktree: true,
                        repoPath: nil,
                        branch: customBranchDraft
                    )
                } label: {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isDirectWorktreeActive ? palette.fgPrimary : palette.fgMuted)
                            .frame(width: 16)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OrbitL10n.tr("Worktree"))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                            if let branch = gitInfo.rootBranch, !branch.isEmpty {
                                Text("\(OrbitL10n.tr("New isolated branch from")) \(branch)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            } else {
                                Text(OrbitL10n.tr("Create an isolated Git worktree"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                        Spacer(minLength: 6)
                        if isDirectWorktreeActive {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isDirectWorktreeActive ? palette.activeRowFill : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            // Optional custom worktree branch name when Worktree is active
            if gitInfo.effectiveUsingWorktree {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Branch Name (optional)"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField(OrbitL10n.tr("auto"), text: $customBranchDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .onChange(of: customBranchDraft) { _, next in
                            store.setDraftWorktreeConfig(
                                useWorktree: true,
                                repoPath: store.composerParity.draftWorktreeRepoPath,
                                branch: next
                            )
                        }
                        .onSubmit {
                            isWorktreePopoverOpen = false
                        }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }

            // Nested Git Repos sub-selector
            if !gitInfo.nestedGitRepos.isEmpty {
                OrbitMacHairline()
                    .padding(.vertical, 2)

                Text(
                    gitInfo.isDirectGitRepo
                        ? OrbitL10n.tr("Nested Git Repositories")
                        : OrbitL10n.tr("Project Git Repositories")
                )
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 10)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(gitInfo.nestedGitRepos, id: \.path) { repo in
                            let isSelected = gitInfo.effectiveUsingWorktree
                                && store.composerParity.draftWorktreeRepoPath == repo.path
                            Button {
                                store.setDraftWorktreeConfig(
                                    useWorktree: true,
                                    repoPath: repo.path,
                                    branch: customBranchDraft
                                )
                                isWorktreePopoverOpen = false
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                                        .frame(width: 15)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(repo.relativePath.isEmpty ? repo.name : repo.relativePath)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        if let branch = repo.gitBranch, !branch.isEmpty {
                                            Text("\(OrbitL10n.tr("New branch from")) \(branch)")
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 6)
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(isSelected ? palette.activeRowFill : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 168)
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
        .frame(width: 312)
    }

    // MARK: - Hero Data Builders

    private func buildHeroProjects(
        hostId: String,
        cleanSelectedCwd: String,
        hostDetail: FfiHostDetail?
    ) -> [HeroProjectOption] {
        let sidebar = store.fleet.sidebar
        let hidden = store.sidebarPrefs.hiddenProjectKeys
        let sidebarHostProjects = (sidebar?.projects ?? []).filter { proj in
            (hostId.isEmpty || proj.hostId == hostId) && !proj.isHomeWorkspace
        }

        var items: [HeroProjectOption] = []
        var seen = Set<String>()
        var sidebarByPath: [String: FfiSidebarProjectGroup] = [:]

        for proj in sidebarHostProjects {
            let norm = OrbitProjectMatcher.normalizeProjectPath(proj.primaryCwd)
            sidebarByPath[norm] = proj
            for dir in proj.directories {
                let dNorm = OrbitProjectMatcher.normalizeProjectPath(dir)
                if sidebarByPath[dNorm] == nil {
                    sidebarByPath[dNorm] = proj
                }
            }
        }

        func appendIfUnique(_ opt: HeroProjectOption) {
            let key = "\(opt.hostId)::\(OrbitProjectMatcher.normalizeProjectPath(opt.path))"
            guard seen.insert(key).inserted else { return }
            items.append(opt)
        }

        for (idx, proj) in sidebarHostProjects.enumerated() {
            let norm = OrbitProjectMatcher.normalizeProjectPath(proj.primaryCwd)
            let allVisible = OrbitMacSidebarPresentation.allVisibleConversations(for: proj)
            if OrbitMacSidebarPresentation.isProjectHiddenByOverlay(
                project: proj,
                allVisibleConversations: allVisible,
                hiddenProjectKeys: hidden,
                selectedHostId: hostId.isEmpty ? nil : hostId,
                activeCwd: cleanSelectedCwd
            ) { continue }
            appendIfUnique(
                HeroProjectOption(
                    id: proj.id,
                    hostId: proj.hostId,
                    name: proj.name.isEmpty ? OrbitProjectMatcher.basenameOfProjectPath(norm) : proj.name,
                    path: norm,
                    directories: proj.directories.isEmpty ? [norm] : proj.directories,
                    branch: proj.gitBranch,
                    isSidebarProject: true,
                    sidebarRank: idx
                )
            )
        }

        for lp in sidebar?.launchpadProjects ?? [] {
            if !hostId.isEmpty && lp.hostId != hostId { continue }
            let norm = OrbitProjectMatcher.normalizeProjectPath(lp.path)
            if norm == "~" || norm.lowercased().contains("/worktrees/") { continue }
            let hiddenKey = "\(lp.hostId)::\(norm)"
            let matched = sidebarByPath[norm]
            if matched?.conversations.isEmpty != false && hidden.contains(hiddenKey) { continue }
            appendIfUnique(
                HeroProjectOption(
                    id: matched?.id ?? lp.id,
                    hostId: lp.hostId,
                    name: matched?.name ?? (lp.name.isEmpty ? OrbitProjectMatcher.basenameOfProjectPath(norm) : lp.name),
                    path: norm,
                    directories: matched?.directories ?? [norm],
                    branch: lp.branch ?? matched?.gitBranch,
                    isSidebarProject: matched != nil,
                    sidebarRank: Int.max
                )
            )
        }

        if !hostId.isEmpty,
           !cleanSelectedCwd.isEmpty,
           cleanSelectedCwd != "~",
           !cleanSelectedCwd.lowercased().contains("/worktrees/"),
           !items.contains(where: { $0.hostId == hostId && matchesDirectories($0.directories, cwd: cleanSelectedCwd) }) {
            let branch = hostDetail?.workspaces.first(where: {
                !$0.isWorktree && OrbitProjectMatcher.normalizeProjectPath($0.cwd) == cleanSelectedCwd
            })?.gitBranch ?? hostDetail?.discoveredProjects.first(where: {
                OrbitProjectMatcher.normalizeProjectPath($0.path) == cleanSelectedCwd
            })?.gitBranch
            items.insert(
                HeroProjectOption(
                    id: "\(hostId)::\(cleanSelectedCwd)",
                    hostId: hostId,
                    name: OrbitProjectMatcher.basenameOfProjectPath(cleanSelectedCwd),
                    path: cleanSelectedCwd,
                    directories: [cleanSelectedCwd],
                    branch: branch,
                    isSidebarProject: true,
                    sidebarRank: -1
                ),
                at: 0
            )
        }

        return items
    }

    private func computeDuplicateProjectNames(_ projects: [HeroProjectOption]) -> Set<String> {
        var counts: [String: Int] = [:]
        for p in projects {
            counts[p.name.lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.map(\.key))
    }

    private func matchesDirectories(_ directories: [String], cwd: String) -> Bool {
        let normCwd = OrbitProjectMatcher.normalizeProjectPath(cwd)
        return directories.contains { OrbitProjectMatcher.normalizeProjectPath($0) == normCwd }
    }

    private func resolveCuratedWorkspaces(hostId: String, cleanSelectedCwd: String) -> [FfiSidebarWorkspaceGroup] {
        guard let sidebar = store.fleet.sidebar else { return [] }
        guard let proj = sidebar.projects.first(where: {
            $0.hostId == hostId && matchesDirectories($0.directories.isEmpty ? [$0.primaryCwd] : $0.directories, cwd: cleanSelectedCwd)
        }) else {
            return []
        }
        return proj.workspaces.filter(\.isCurated)
    }

    private func resolveGitEnvironment(
        hostId: String,
        cleanSelectedCwd: String,
        hostDetail: FfiHostDetail?,
        activeProject: HeroProjectOption?
    ) -> ResolvedGitEnvironment {
        let cached = store.composerParity.gitReposCache["\(hostId)::\(cleanSelectedCwd)"]
            ?? hostDetail?.gitReposByCwd[cleanSelectedCwd]
        let sidebarProj = store.fleet.sidebar?.projects.first(where: {
            $0.hostId == hostId && matchesDirectories($0.directories.isEmpty ? [$0.primaryCwd] : $0.directories, cwd: cleanSelectedCwd)
        })
        let launchpadProj = store.fleet.sidebar?.launchpadProjects.first(where: {
            $0.hostId == hostId && OrbitProjectMatcher.normalizeProjectPath($0.path) == cleanSelectedCwd
        })
        let discoveredProj = hostDetail?.discoveredProjects.first(where: {
            OrbitProjectMatcher.normalizeProjectPath($0.path) == cleanSelectedCwd
        })

        let isDirectGit = cached?.isGitRepo
            ?? sidebarProj?.isGitRepo
            ?? launchpadProj?.isGitRepo
            ?? discoveredProj?.isGitRepo
            ?? false
        let nested = cached?.nestedGitRepos
            ?? sidebarProj?.nestedGitRepos
            ?? launchpadProj?.nestedGitRepos
            ?? []
        let rootBranch: String? = isDirectGit
            ? (cached?.gitBranch ?? activeProject?.branch ?? sidebarProj?.gitBranch ?? discoveredProj?.gitBranch)
            : nil
        let selectedNested = store.composerParity.draftWorktreeRepoPath.flatMap { path in
            nested.first(where: { $0.path == path })
        }
        let effectiveWorktree = store.effectiveDraftUseWorktree && (isDirectGit || selectedNested != nil)
        return ResolvedGitEnvironment(
            isDirectGitRepo: isDirectGit,
            rootBranch: rootBranch,
            nestedGitRepos: nested,
            selectedNestedRepo: selectedNested,
            effectiveUsingWorktree: effectiveWorktree
        )
    }
}

private struct OrbitHeroPillChrome<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(
            Capsule()
                .fill(isHovered ? palette.subtleFill : Color.clear)
        )
        .contentShape(Capsule())
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
