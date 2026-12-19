import AppKit
import Foundation
import SwiftUI

// MARK: - Plan Shelf Extraction Logic (Rust SSOT Insights + Turn TodoWrite / update_plan Fallback)

public enum OrbitComposerPlanShelfLogic {
    private static let planToolNames: Set<String> = [
        "todowrite",
        "todo_write",
        "write_todos",
        "update_plan",
        "update_steps",
        "task_update",
        "taskupdate",
        "task_create",
        "taskcreate",
    ]

    /// Extracts the latest checklist steps for the docked Plan Shelf.
    /// Prefers authoritative Rust SSOT `insightsPlanSteps` when non-empty, and otherwise scans
    /// `turns` in reverse order for the most recent `TodoWrite` / `update_plan` tool call.
    public static func extractPlanShelf(
        from turns: [FfiStageTurn],
        insightsPlanSteps: [SessionPlanStepView] = []
    ) -> [OrbitPlanStepItem] {
        if !insightsPlanSteps.isEmpty {
            return insightsPlanSteps.map { step in
                OrbitPlanStepItem(
                    id: step.id,
                    title: step.title,
                    status: mapFfiStatus(step.status),
                    activeForm: step.activeForm,
                    updatedSeq: Int64(min(step.updatedSeq, UInt64(Int64.max)))
                )
            }
        }

        for turn in turns.reversed() {
            var candidateItems: [FfiTimelineItem] = []
            for segment in turn.liveSegments {
                if case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _) = segment {
                    candidateItems.append(contentsOf: items)
                }
            }
            candidateItems.append(contentsOf: turn.foldedSteps)

            for item in candidateItems.reversed() {
                guard case let .toolCall(seq, _, _, _, _, detail, _, _, _) = item,
                      case let .generic(toolName, argumentsJson) = detail else {
                    continue
                }
                let normalizedTool = toolName
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard planToolNames.contains(normalizedTool) else { continue }
                let parsed = parsePlanSteps(fromArgumentsJson: argumentsJson, seq: seq)
                if !parsed.isEmpty {
                    return parsed
                }
            }
        }
        return []
    }

    public static func extractPlanShelf(from turns: [FfiStageTurn]) -> [OrbitPlanStepItem] {
        extractPlanShelf(from: turns, insightsPlanSteps: [])
    }

    private static func mapFfiStatus(_ status: SessionPlanStepStatus) -> OrbitPlanInputStepStatus {
        switch status {
        case .pending: return .pending
        case .inProgress: return .inProgress
        case .completed: return .completed
        case .skipped: return .skipped
        case .failed: return .failed
        }
    }

    private static func parsePlanSteps(fromArgumentsJson json: String, seq: UInt64) -> [OrbitPlanStepItem] {
        guard let data = json.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        let entries: [[String: Any]]? = (raw["todos"] as? [[String: Any]])
            ?? (raw["plan"] as? [[String: Any]])
            ?? (raw["steps"] as? [[String: Any]])
            ?? (raw["items"] as? [[String: Any]])

        guard let entries, !entries.isEmpty else { return [] }
        let safeSeq = Int64(min(seq, UInt64(Int64.max)))

        var out: [OrbitPlanStepItem] = []
        out.reserveCapacity(entries.count)
        for (idx, dict) in entries.enumerated() {
            let title = (dict["content"] as? String)
                ?? (dict["title"] as? String)
                ?? (dict["step"] as? String)
                ?? (dict["subject"] as? String)
                ?? ""
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else { continue }

            let rawId = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (rawId?.isEmpty == false) ? (rawId ?? "step-\(idx)") : "step-\(idx)-\(cleanTitle.prefix(24))"
            let rawStatus = ((dict["status"] as? String) ?? "pending")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let status: OrbitPlanInputStepStatus = {
                switch rawStatus {
                case "in_progress", "in-progress", "running", "active":
                    return .inProgress
                case "completed", "done", "finished":
                    return .completed
                case "skipped", "canceled", "cancelled":
                    return .skipped
                case "failed", "error":
                    return .failed
                default:
                    return .pending
                }
            }()
            let activeForm = ((dict["activeForm"] as? String) ?? (dict["active_form"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(
                OrbitPlanStepItem(
                    id: id,
                    title: cleanTitle,
                    status: status,
                    activeForm: (activeForm?.isEmpty == false) ? activeForm : nil,
                    updatedSeq: safeSeq
                )
            )
        }
        return out
    }
}

// MARK: - 1. Hero Launchpad Header (Host, Project, Curated Group, Agent Profile & Worktree/Local)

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

// MARK: - 2. Docked Collapsible ToDo / Plan Checklist Shelf Above Composer

public struct OrbitMacComposerPlanShelfView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var stageStore: OrbitStageStore

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storedPreference: OrbitPlanShelfPreference?
    @State private var isHeaderHovered: Bool = false
    @State private var cachedScopeKey: String = ""
    @State private var cachedSteps: [OrbitPlanStepItem] = []
    @State private var cachedLatestAnchorSeq: Int64? = nil
    @State private var cachedSourceTurn: Int64? = nil
    @State private var cachedPlan: OrbitPlanDescription? = nil

    private struct PlanDerivationKey: Equatable {
        let scope: String
        let auxRevision: UInt64
        let outlineVersion: UInt64
        let totalTurnCount: UInt32
        let insightsPlanSteps: [SessionPlanStepView]
        let activityMode: OrbitPlanActivityMode
    }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        stageStore: OrbitStageStore
    ) {
        self.store = store
        self.preferences = preferences
        self.stageStore = stageStore
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = stageStore.scope.storageKey
        let insightsPlanSteps = stageStore.insights?.planSteps ?? []
        let hasPendingDecisions = !stageStore.pendingPermissions.isEmpty
            || !stageStore.pendingQuestions.isEmpty
            || stageStore.pendingPlanApproval != nil
        let agent = store.activeAgent ?? stageStore.agentCard
        let activeGoal = store.activeGoalForSession(hostId: stageStore.scope.hostId, agentId: stageStore.scope.agentId)
        let armedTimersCount = OrbitMacStageOverviewLogic.armedTimers(
            for: stageStore.scope.agentId,
            in: store.fleet.hostDetailsById[stageStore.scope.hostId]
        ).count
        let activityMode = OrbitPlanShelfModel.resolveActivityMode(
            OrbitPlanActivityInput(
                isForegroundRunning: agent?.isForegroundRunning ?? false,
                hasPendingDecisions: hasPendingDecisions,
                isAwaitingPermission: agent?.isAwaitingPermission ?? false,
                hasBackgroundTasks: agent?.hasBackgroundTasks ?? false,
                hasRunningSubagents: agent?.hasRunningSubagents ?? false,
                hasArmedTimers: agent?.hasArmedTimers ?? false,
                activeSubagentsCount: stageStore.insights?.subagents.filter({ $0.status == .running }).count ?? 0,
                runningBackgroundTasksCount: stageStore.insights?.backgroundTasks.filter({ $0.status == .running }).count ?? 0,
                armedTimersCount: armedTimersCount,
                hasActiveGoal: activeGoal != nil
            )
        )
        // Observe strictly structural/aux revisions (`auxRevision`, `outlineVersion`, `totalTurnCount`,
        // `insights?.planSteps`) — NEVER read `stageStore.turns` or run `JSONEncoder` in `body` so
        // 30Hz streamed text deltas never invalidate or re-encode the Plan Shelf!
        let derivationKey = PlanDerivationKey(
            scope: scope,
            auxRevision: stageStore.auxRevision,
            outlineVersion: stageStore.outlineVersion,
            totalTurnCount: stageStore.totalTurnCount,
            insightsPlanSteps: insightsPlanSteps,
            activityMode: activityMode
        )
        let plan = (cachedScopeKey == scope) ? cachedPlan : nil
        let sourceTurn = (cachedScopeKey == scope) ? cachedSourceTurn : nil
        let baselinePref = (cachedScopeKey == scope ? storedPreference : nil)
            ?? store.composerParity.planShelfCache.get(scope: scope)
        let effectivePref = OrbitPlanShelfModel.reconcile(
            previous: baselinePref,
            plan: plan,
            sourceTurn: sourceTurn
        )

        Group {
            if let plan, let pref = effectivePref, !pref.dismissed {
                let isOpen = pref.open && !hasPendingDecisions
                let progressRatio = plan.rows.isEmpty ? 0.0 : Double(plan.done) / Double(plan.rows.count)
                let summaryText = plan.headline?.title
                    ?? (plan.skipped > 0 ? OrbitL10n.tr("Finished") : OrbitL10n.tr("All steps completed"))
                let isActivelyRunning = plan.headline?.state == .running

                VStack(alignment: .leading, spacing: 0) {
                    // Compact Header Row
                    HStack(spacing: 8) {
                        Button {
                            guard !hasPendingDecisions else { return }
                            let next = OrbitPlanShelfModel.toggledOpen(preference: pref, plan: plan)
                            storedPreference = next
                            store.composerParity.planShelfCache.save(scope: scope, preference: next)
                        } label: {
                            HStack(spacing: 8) {
                                OrbitMacPlanProgressRing(
                                    progress: progressRatio,
                                    allSettled: plan.allSettled,
                                    hasFailure: plan.hasFailure,
                                    isRunning: isActivelyRunning,
                                    palette: palette,
                                    reduceMotion: reduceMotion
                                )

                                Text(OrbitL10n.tr("Plan"))
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)

                                if !isOpen {
                                    Text("·")
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.fgFaint)

                                    Text(summaryText)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(
                                            plan.hasFailure
                                                ? palette.danger
                                                : (plan.allSettled ? palette.direct : palette.fgSecondary)
                                        )
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 6)

                                Text("\(plan.done) / \(plan.rows.count) \(OrbitL10n.tr("done"))")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(plan.allSettled ? palette.direct : palette.fgMuted)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(
                                        (plan.allSettled ? palette.direct.opacity(0.12) : palette.subtleFill),
                                        in: Capsule()
                                    )

                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                                    .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isOpen)
                            }
                            .padding(.leading, 13)
                            .padding(.trailing, plan.canDismiss ? 6 : 13)
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(hasPendingDecisions)

                        if plan.canDismiss {
                            Button {
                                var next = pref
                                next.dismissed = true
                                next.open = false
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    storedPreference = next
                                    store.composerParity.planShelfCache.save(scope: scope, preference: next)
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 22, height: 22)
                                    .background(palette.subtleFill.opacity(isHeaderHovered ? 1 : 0.6), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 8)
                            .help(OrbitL10n.tr("Dismiss Plan Checklist"))
                        }
                    }
                    .background(isHeaderHovered && !hasPendingDecisions ? palette.subtleFill.opacity(0.55) : Color.clear)
                    .onHover { isHeaderHovered = $0 }

                    // Expanded Checklist Body (bottom-anchored so checklist rows stay motionless
                    // while the top header glides smoothly down toward the stationary Composer).
                    OrbitMacCollapsibleRegion(
                        isExpanded: isOpen,
                        anchor: .bottom,
                        resetIdentity: scope,
                        showTopHairline: true
                    ) {
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(plan.rows) { row in
                                    OrbitMacPlanStepRowView(
                                        row: row,
                                        palette: palette,
                                        reduceMotion: reduceMotion
                                    )
                                }
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                        }
                        .frame(maxHeight: 176)
                    }
                }
                .opacity(hasPendingDecisions ? 0.72 : 1.0)
                .orbitLiquidGlassSurface(cornerRadius: 16)
                .environment(\.orbitPalette, palette)
            }
        }
        .onChange(of: derivationKey, initial: true) { _, nextKey in
            recomputeDerivedPlan(for: nextKey)
        }
    }

    private func recomputeDerivedPlan(for key: PlanDerivationKey) {
        let steps: [OrbitPlanStepItem]
        if !key.insightsPlanSteps.isEmpty {
            steps = OrbitComposerPlanShelfLogic.extractPlanShelf(
                from: [],
                insightsPlanSteps: key.insightsPlanSteps
            )
        } else {
            steps = OrbitComposerPlanShelfLogic.extractPlanShelf(
                from: stageStore.turns,
                insightsPlanSteps: []
            )
        }

        let lastTurn = stageStore.turns.last
        let latestAnchorSeq: Int64? = lastTurn.map { Int64(min($0.anchorSeq, UInt64(Int64.max))) }
        let sourceTurn: Int64? = lastTurn.map { Int64($0.turnIndex) }

        let scopeChanged = cachedScopeKey != key.scope
        let inputsChanged = scopeChanged
            || cachedSteps != steps
            || cachedLatestAnchorSeq != latestAnchorSeq
            || cachedSourceTurn != sourceTurn
            || cachedPlan?.activityMode != key.activityMode

        if inputsChanged {
            let nextPlan = OrbitPlanShelfModel.describePlan(
                steps: steps,
                activityMode: key.activityMode,
                latestTurnAnchorSeq: latestAnchorSeq
            )
            cachedScopeKey = key.scope
            if cachedSteps != steps { cachedSteps = steps }
            if cachedLatestAnchorSeq != latestAnchorSeq { cachedLatestAnchorSeq = latestAnchorSeq }
            if cachedSourceTurn != sourceTurn { cachedSourceTurn = sourceTurn }
            if cachedPlan != nextPlan { cachedPlan = nextPlan }
        }

        let baselinePref = (scopeChanged ? nil : storedPreference)
            ?? store.composerParity.planShelfCache.get(scope: key.scope)
        let reconciled = OrbitPlanShelfModel.reconcile(
            previous: baselinePref,
            plan: cachedPlan,
            sourceTurn: cachedSourceTurn
        )
        if storedPreference != reconciled {
            storedPreference = reconciled
        }
        store.composerParity.planShelfCache.save(scope: key.scope, preference: reconciled)
    }
}

private struct OrbitMacPlanProgressRing: View, Equatable {
    let progress: Double
    let allSettled: Bool
    let hasFailure: Bool
    let isRunning: Bool
    let palette: OrbitPalette
    let reduceMotion: Bool

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        let ringTint: Color = hasFailure ? palette.danger : (allSettled ? palette.direct : palette.fgPrimary)

        ZStack {
            Circle()
                .stroke(palette.borderDefault, lineWidth: 2)

            Circle()
                .trim(from: 0, to: clamped)
                .stroke(ringTint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: clamped)

            if allSettled {
                Image(systemName: "checkmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(palette.direct)
            } else if hasFailure {
                Image(systemName: "exclamationmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(palette.danger)
            } else if isRunning {
                Circle()
                    .fill(palette.fgPrimary)
                    .frame(width: 4, height: 4)
            }
        }
        .frame(width: 15, height: 15)
    }
}

private struct OrbitMacPlanStepRowView: View, Equatable {
    let row: OrbitPlanPresentedRow
    let palette: OrbitPalette
    let reduceMotion: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            stepIcon
                .frame(width: 14, height: 18)

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(row.title)
                    .font(.system(size: 12.5, weight: row.state == .running ? .medium : .regular))
                    .foregroundStyle(titleColor)
                    .strikethrough(row.state == .completed || row.state == .skipped, color: palette.fgFaint)
                    .fixedSize(horizontal: false, vertical: true)

                if let suffix = inlineStateLabel {
                    Text("(\(suffix))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(row.state == .failed ? palette.danger : palette.fgMuted)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var stepIcon: some View {
        switch row.state {
        case .running:
            if reduceMotion {
                Image(systemName: "circle.inset.filled")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.72)
            }
        case .waiting:
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.warning)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.direct)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgFaint)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.danger)
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(palette.fgFaint)
        }
    }

    private var titleColor: Color {
        switch row.state {
        case .running: return palette.fgPrimary
        case .completed, .skipped: return palette.fgMuted
        case .failed: return palette.danger
        case .pending, .waiting: return palette.fgSecondary
        }
    }

    private var inlineStateLabel: String? {
        switch row.state {
        case .waiting: return OrbitL10n.tr("Waiting")
        case .skipped: return OrbitL10n.tr("Skipped")
        case .failed: return OrbitL10n.tr("Failed")
        case .running, .completed, .pending: return nil
        }
    }
}

// MARK: - 3. Docked Collapsible Autonomous Goal Shelf Above Composer

public struct OrbitMacComposerGoalShelfView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let hostId: String
    public let agentId: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storedPreference: OrbitGoalShelfPreference?
    @State private var isHovered: Bool = false
    @State private var isActionBusy: Bool = false
    @State private var autoDismissTask: Task<Void, Never>?

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hostId: String,
        agentId: String
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = "\(hostId)::\(agentId)"
        let goal = store.dockGoalForSession(hostId: hostId, agentId: agentId)
        let stageStore = store.stagePool.existingStore(for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId))
        let hasPendingDecisions = (stageStore?.pendingPermissions.isEmpty == false)
            || (stageStore?.pendingQuestions.isEmpty == false)
            || (stageStore?.pendingPlanApproval != nil)
        let latestAnchorSeq: Int64? = stageStore?.turns.last.map { Int64(min($0.anchorSeq, UInt64(Int64.max))) }
        let shelfRecord = goal.map(Self.toShelfRecord)
        let baselinePref = storedPreference ?? store.composerParity.goalShelfCache.get(scope: scope)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let effectivePref = OrbitGoalShelfModel.reconcile(
            previous: baselinePref,
            goal: shelfRecord,
            latestTurnAnchorSeq: latestAnchorSeq,
            isDismissed: { store.sidebarPrefs.dismissedGoalIds.contains($0) },
            nowMs: nowMs
        )
        let syncId = "\(scope)::\(goal?.goalId ?? "none")::\(goal?.updatedAtMs ?? 0)::\(latestAnchorSeq ?? -1)::\(store.sidebarPrefs.dismissedGoalIds.count)"
        let shouldAutoDismiss = OrbitGoalShelfModel.shouldScheduleAutoDismiss(
            preference: effectivePref,
            isHovered: isHovered
        ) && !hasPendingDecisions

        Group {
            if let goal, let pref = effectivePref, !pref.dismissed {
                let isOpen = pref.open && !hasPendingDecisions
                let isControllable = goal.status == .running || goal.status == .verifying || goal.status == .paused
                let isPaused = goal.status == .paused
                let isVerifying = goal.status == .verifying
                let isFinished = !isControllable
                let passedCount = goal.criteria.filter(\.passed).count
                let totalCount = goal.criteria.count

                VStack(alignment: .leading, spacing: 0) {
                    // Header Bar
                    HStack(spacing: 6) {
                        Button {
                            guard !hasPendingDecisions else { return }
                            var next = pref
                            next.open.toggle()
                            if next.open {
                                next.settledLive = false
                            }
                            storedPreference = next
                            store.composerParity.goalShelfCache.save(scope: scope, preference: next)
                        } label: {
                            HStack(spacing: 7) {
                                goalStatusIcon(for: goal.status, palette: palette)
                                    .frame(width: 15, height: 15)

                                Text(goalStatusLabel(for: goal.status))
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(goalStatusColor(for: goal.status, palette: palette))

                                if !isOpen {
                                    Text("·")
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.fgFaint)

                                    Text(goal.objective)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 6)

                                if totalCount > 0 {
                                    Text("\(passedCount)/\(totalCount)")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(passedCount == totalCount ? palette.direct : palette.fgMuted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())
                                }

                                if goal.maxIterations > 0 {
                                    Text("\(goal.currentIteration)/\(goal.maxIterations)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgFaint)
                                }

                                goalElapsedView(goal: goal, palette: palette)

                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                                    .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isOpen)
                            }
                            .padding(.leading, 13)
                            .padding(.trailing, 4)
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(hasPendingDecisions)

                        // Inline Control Buttons
                        HStack(spacing: 2) {
                            if isControllable && !isVerifying,
                               let cmd = goal.verifyCommand, !cmd.isEmpty {
                                OrbitShelfIconButton(
                                    symbol: "checkmark.circle",
                                    tooltip: OrbitL10n.tr("Verify Now"),
                                    disabled: isActionBusy
                                ) {
                                    runGoalAction {
                                        await store.triggerGoalVerify(hostId: hostId, goalId: goal.goalId)
                                    }
                                }
                            }

                            if isControllable && !isVerifying {
                                OrbitShelfIconButton(
                                    symbol: isPaused ? "play.fill" : "pause.fill",
                                    tooltip: isPaused ? OrbitL10n.tr("Resume Goal") : OrbitL10n.tr("Pause Goal"),
                                    disabled: isActionBusy
                                ) {
                                    runGoalAction {
                                        await store.pauseOrResumeGoal(hostId: hostId, goalId: goal.goalId, pause: !isPaused)
                                    }
                                }
                            }

                            if isControllable {
                                OrbitShelfIconButton(
                                    symbol: "pencil",
                                    tooltip: OrbitL10n.tr("Edit Goal"),
                                    disabled: isActionBusy
                                ) {
                                    store.ui.editGoalRequest = OrbitMacEditGoalRequest(hostId: hostId, goal: goal)
                                }

                                OrbitShelfIconButton(
                                    symbol: "stop.fill",
                                    tooltip: OrbitL10n.tr("Cancel Goal"),
                                    tint: palette.danger,
                                    disabled: isActionBusy
                                ) {
                                    runGoalAction {
                                        await store.cancelGoal(hostId: hostId, goalId: goal.goalId)
                                    }
                                }
                            }

                            if isFinished {
                                OrbitShelfIconButton(
                                    symbol: "xmark",
                                    tooltip: OrbitL10n.tr("Dismiss"),
                                    disabled: false
                                ) {
                                    dismissFinishedGoal(goalId: goal.goalId, scope: scope, currentPref: pref)
                                }
                            }
                        }
                        .padding(.trailing, 8)
                    }

                    // Expanded Details (bottom-anchored so goal content stays motionless above Composer).
                    OrbitMacCollapsibleRegion(
                        isExpanded: isOpen,
                        anchor: .bottom,
                        resetIdentity: "\(scope)::\(goal.goalId)",
                        showTopHairline: true
                    ) {
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(goal.objective)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(palette.fgPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)

                                if isPaused && (goal.pauseReason != nil || !goal.pausedByUser) {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.warning)
                                            .padding(.top, 1)
                                        VStack(alignment: .leading, spacing: 2) {
                                            if let reason = goal.pauseReason, !reason.isEmpty {
                                                Text(reason)
                                                    .font(.system(size: 11.5, weight: .medium))
                                                    .foregroundStyle(palette.fgPrimary)
                                            }
                                            if !goal.pausedByUser {
                                                Text(OrbitL10n.tr("Auto-paused after consecutive verification failures. Resume when ready."))
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(palette.fgMuted)
                                            }
                                        }
                                        Spacer(minLength: 6)
                                        OrbitMacPillButton(
                                            title: OrbitL10n.tr("Resume"),
                                            systemImage: "play.fill"
                                        ) {
                                            runGoalAction {
                                                await store.pauseOrResumeGoal(hostId: hostId, goalId: goal.goalId, pause: false)
                                            }
                                        }
                                        .disabled(isActionBusy)
                                    }
                                    .padding(9)
                                    .background(
                                        palette.warning.opacity(palette.isDark ? 0.14 : 0.09),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5)
                                    )
                                }

                                if !goal.criteria.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(goal.criteria, id: \.id) { criterion in
                                            OrbitMacGoalCriterionRow(criterion: criterion, palette: palette)
                                        }
                                    }
                                }

                                if let cmd = goal.verifyCommand, !cmd.isEmpty {
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "terminal")
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundStyle(palette.fgMuted)
                                            Text("$ \(cmd)")
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .foregroundStyle(palette.fgSecondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer(minLength: 6)
                                            if let exitCode = goal.lastVerifyExitCode {
                                                let ok = exitCode == 0
                                                Text("exit \(exitCode)")
                                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                                    .foregroundStyle(ok ? palette.direct : palette.danger)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        (ok ? palette.direct : palette.danger).opacity(0.13),
                                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    )
                                            }
                                        }

                                        if let exitCode = goal.lastVerifyExitCode,
                                           exitCode != 0,
                                           let output = goal.lastVerifyOutput?.trimmingCharacters(in: .whitespacesAndNewlines),
                                           !output.isEmpty {
                                            let tail = String(output.suffix(600))
                                            ScrollView(.vertical, showsIndicators: true) {
                                                Text(tail)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.fgMuted)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .textSelection(.enabled)
                                            }
                                            .frame(maxHeight: 86)
                                            .padding(8)
                                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                                            )
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 10)
                        }
                        .frame(maxHeight: 224)
                    }
                }
                .opacity(hasPendingDecisions ? 0.72 : 1.0)
                .orbitLiquidGlassSurface(cornerRadius: 16)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(isPaused ? palette.warning.opacity(0.45) : Color.clear, lineWidth: 0.75)
                )
                .onHover { hovering in
                    isHovered = hovering
                }
                .environment(\.orbitPalette, palette)
            }
        }
        .task(id: syncId) {
            if storedPreference != effectivePref {
                storedPreference = effectivePref
            }
            store.composerParity.goalShelfCache.save(scope: scope, preference: effectivePref)
        }
        .onChange(of: shouldAutoDismiss, initial: true) { _, eligible in
            autoDismissTask?.cancel()
            autoDismissTask = nil
            guard eligible, let goal, let pref = effectivePref else { return }
            let targetGoalId = goal.goalId
            autoDismissTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: UInt64(OrbitGoalShelfModel.succeededAutoDismissMs) * 1_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, !isHovered else { return }
                dismissFinishedGoal(goalId: targetGoalId, scope: scope, currentPref: pref)
            }
        }
        .onDisappear {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        }
    }

    private func runGoalAction(_ operation: @escaping @MainActor () async -> Void) {
        guard !isActionBusy else { return }
        isActionBusy = true
        Task { @MainActor in
            defer { isActionBusy = false }
            await operation()
        }
    }

    private func dismissFinishedGoal(goalId: String, scope: String, currentPref: OrbitGoalShelfPreference) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        var next = currentPref
        next.open = false
        next.dismissed = true
        next.settledLive = false
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            storedPreference = next
            store.composerParity.goalShelfCache.save(scope: scope, preference: next)
        }
        store.persistDismissedGoalId(goalId)
    }

    @ViewBuilder
    private func goalStatusIcon(for status: FfiGoalStatus, palette: OrbitPalette) -> some View {
        switch status {
        case .running:
            if reduceMotion {
                Circle().fill(palette.direct).frame(width: 7, height: 7)
            } else {
                ProgressView().controlSize(.mini).scaleEffect(0.72).tint(palette.direct)
            }
        case .verifying:
            if reduceMotion {
                Circle().fill(palette.accentSky).frame(width: 7, height: 7)
            } else {
                ProgressView().controlSize(.mini).scaleEffect(0.72).tint(palette.accentSky)
            }
        case .paused:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.warning)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.direct)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.danger)
        case .canceled:
            Image(systemName: "target")
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func goalStatusLabel(for status: FfiGoalStatus) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Goal Running")
        case .verifying: return OrbitL10n.tr("Verifying")
        case .paused: return OrbitL10n.tr("Goal Paused")
        case .succeeded: return OrbitL10n.tr("Goal Succeeded")
        case .failed: return OrbitL10n.tr("Goal Failed")
        case .canceled: return OrbitL10n.tr("Goal Canceled")
        }
    }

    private func goalStatusColor(for status: FfiGoalStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .paused: return palette.warning
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        case .verifying: return palette.accentSky
        case .running, .canceled: return palette.fgPrimary
        }
    }

    @ViewBuilder
    private func goalElapsedView(goal: FfiGoalRunRecord, palette: OrbitPalette) -> some View {
        let isLive = goal.status == .running || goal.status == .verifying
        let record = Self.toShelfRecord(goal)
        if isLive {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                let secs = OrbitGoalShelfModel.computeGoalElapsedSecs(record, nowMs: nowMs)
                Text(OrbitGoalShelfModel.formatGoalDuration(totalSeconds: secs))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
            }
        } else {
            let secs = OrbitGoalShelfModel.computeGoalElapsedSecs(
                record,
                nowMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            Text(OrbitGoalShelfModel.formatGoalDuration(totalSeconds: secs))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
        }
    }

    private static func toShelfRecord(_ goal: FfiGoalRunRecord) -> OrbitGoalShelfRecord {
        let status: OrbitGoalRunStatus = {
            switch goal.status {
            case .running: return .running
            case .verifying: return .verifying
            case .paused: return .paused
            case .succeeded: return .succeeded
            case .failed: return .failed
            case .canceled: return .canceled
            }
        }()
        return OrbitGoalShelfRecord(
            goalId: goal.goalId,
            status: status,
            startedAtMs: Int64(min(goal.startedAtMs, UInt64(Int64.max))),
            updatedAtMs: Int64(min(goal.updatedAtMs, UInt64(Int64.max))),
            finishedAtMs: goal.finishedAtMs.map { Int64(min($0, UInt64(Int64.max))) },
            activeDurationSecs: Int64(min(goal.activeDurationSecs, UInt64(Int64.max)))
        )
    }
}

private struct OrbitMacGoalCriterionRow: View, Equatable {
    let criterion: FfiGoalCriterion
    let palette: OrbitPalette

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: criterion.passed ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(criterion.passed ? palette.direct : palette.fgFaint)
                .padding(.top, 1.5)
            Text(criterion.label)
                .font(.system(size: 12))
                .foregroundStyle(criterion.passed ? palette.fgMuted : palette.fgSecondary)
                .strikethrough(criterion.passed, color: palette.fgFaint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

private struct OrbitShelfIconButton: View {
    let symbol: String
    let tooltip: String
    var tint: Color? = nil
    let disabled: Bool
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint ?? (isHovered ? palette.fgPrimary : palette.fgMuted))
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? palette.subtleFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(tooltip)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 4. Native macOS Edit Goal Form Sheet & Replace Goal Confirmation Sheet

public struct OrbitMacEditGoalSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let request: OrbitMacEditGoalRequest
    public let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var objective: String
    @State private var criteriaText: String
    @State private var verifyCommand: String
    @State private var maxIterations: Int
    @State private var maxDurationMinutes: Int
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacEditGoalRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
        let goal = request.goal
        _objective = State(initialValue: goal.objective)
        _criteriaText = State(initialValue: goal.criteria.map(\.label).joined(separator: "\n"))
        _verifyCommand = State(initialValue: goal.verifyCommand ?? "")
        let clampedIter = goal.maxIterations > 0 ? min(200, max(1, Int(goal.maxIterations))) : 25
        _maxIterations = State(initialValue: clampedIter)
        let mins = goal.maxDurationSecs > 0 ? max(5, Int((goal.maxDurationSecs + 59) / 60)) : 60
        _maxDurationMinutes = State(initialValue: min(1_440, mins))
    }

    private var palette: OrbitPalette {
        store.windowPreferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)
    }

    public var body: some View {
        let pal = palette
        let criteriaLines = criteriaText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let canSave = !isSaving && !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(spacing: 0) {
            // Sheet Header
            HStack(spacing: 10) {
                Image(systemName: "target")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pal.fgPrimary)
                    .frame(width: 30, height: 30)
                    .background(pal.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Edit Autonomous Goal"))
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                    Text(OrbitL10n.tr("Adjust objective, criteria, verification command, or run budget."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.fgMuted)
                }

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(pal.fgMuted)
                        .frame(width: 24, height: 24)
                        .background(pal.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .disabled(isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 15)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Objective Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text(OrbitL10n.tr("Objective"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.fgPrimary)

                        TextEditor(text: $objective)
                            .font(.system(size: 13))
                            .foregroundStyle(pal.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 84, maxHeight: 132)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Success Criteria Section
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(OrbitL10n.tr("Success Criteria (one per line)"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(pal.fgPrimary)
                            Spacer()
                            if !criteriaLines.isEmpty {
                                Text("\(criteriaLines.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(pal.fgMuted)
                            }
                        }

                        TextEditor(text: $criteriaText)
                            .font(.system(size: 12.5))
                            .foregroundStyle(pal.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 68, maxHeight: 112)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Verify Command Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text(OrbitL10n.tr("Verification Command"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.fgPrimary)

                        TextField(OrbitL10n.tr("e.g. cargo test --workspace"), text: $verifyCommand)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(pal.fgPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Budget Controls (Max Iterations + Max Duration)
                    OrbitMacSurfaceCard(cornerRadius: 10, fill: pal.recessed) {
                        VStack(spacing: 10) {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(OrbitL10n.tr("Max Turns"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                    Text(OrbitL10n.tr("Maximum autonomous iterations (1–200)"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(pal.fgMuted)
                                }
                                Spacer()
                                Stepper(value: $maxIterations, in: 1...200) {
                                    Text("\(maxIterations)")
                                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(pal.fgPrimary)
                                        .frame(minWidth: 34, alignment: .trailing)
                                }
                                .disabled(isSaving)
                            }

                            OrbitMacHairline()

                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(OrbitL10n.tr("Max Duration"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                    Text(OrbitL10n.tr("Time budget before pausing"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(pal.fgMuted)
                                }
                                Spacer()
                                Stepper(value: $maxDurationMinutes, in: 5...1_440, step: 5) {
                                    Text(OrbitGoalShelfModel.formatGoalDuration(totalSeconds: Int64(maxDurationMinutes) * 60))
                                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(pal.fgPrimary)
                                        .frame(minWidth: 52, alignment: .trailing)
                                }
                                .disabled(isSaving)
                            }
                        }
                        .padding(12)
                    }

                    if let errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(pal.danger)
                            Text(errorMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(pal.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(pal.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                    .disabled(isSaving)
                OrbitMacPillButton(
                    title: OrbitL10n.tr("Save Changes"),
                    isProminent: true,
                    action: { saveGoal(criteria: criteriaLines) }
                )
                .disabled(!canSave)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 540)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
    }

    private func saveGoal(criteria: [String]) {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = OrbitL10n.tr("Goal objective is required")
            return
        }
        isSaving = true
        errorMessage = nil
        let clampedIterations = UInt32(min(200, max(1, maxIterations)))
        let durationSecs = UInt64(max(5, maxDurationMinutes)) * 60
        let cleanVerify = verifyCommand.trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor in
            let saved = await store.updateGoalSettings(
                hostId: request.hostId,
                goalId: request.goal.goalId,
                objective: trimmed,
                criteria: criteria,
                verifyCommand: cleanVerify.isEmpty ? nil : cleanVerify,
                maxIterations: clampedIterations,
                maxDurationSecs: durationSecs
            )
            isSaving = false
            if saved {
                onDismiss()
            } else {
                errorMessage = store.lastActionError ?? OrbitL10n.tr("Unable to save goal settings")
            }
        }
    }
}

public struct OrbitMacReplaceGoalConfirmSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let request: OrbitMacReplaceGoalRequest
    public let onConfirm: (() -> Void)?
    public let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isSubmitting: Bool = false

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacReplaceGoalRequest,
        onConfirm: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onConfirm = onConfirm
        self.onDismiss = onDismiss
    }

    private var palette: OrbitPalette {
        store.windowPreferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)
    }

    public var body: some View {
        let pal = palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pal.warning)
                    .frame(width: 30, height: 30)
                    .background(pal.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Replace Active Goal?"))
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                    Text(OrbitL10n.tr("Starting a new goal will cancel the current autonomous loop."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.fgMuted)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 10) {
                OrbitMacSurfaceCard(cornerRadius: 9, fill: pal.recessed) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Current Goal"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(pal.fgMuted)
                        Text(request.currentGoal.objective)
                            .font(.system(size: 12.5))
                            .foregroundStyle(pal.fgSecondary)
                            .lineLimit(3)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                OrbitMacSurfaceCard(cornerRadius: 9, fill: pal.elevated) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("New Goal"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(pal.accentSky)
                        Text(request.newObjective)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(pal.fgPrimary)
                            .lineLimit(4)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)

            OrbitMacHairline()

            HStack(spacing: 8) {
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)
                OrbitMacPillButton(
                    title: OrbitL10n.tr("Replace Goal"),
                    isProminent: true,
                    action: confirmReplace
                )
                .disabled(isSubmitting)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 460)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
    }

    private func confirmReplace() {
        guard !isSubmitting else { return }
        if let onConfirm {
            onConfirm()
            onDismiss()
            return
        }
        isSubmitting = true
        Task { @MainActor in
            await store.confirmPendingReplaceGoal(request)
            isSubmitting = false
            onDismiss()
        }
    }
}

// MARK: - 5. Docked Queued Prompts Strip Above Composer (Live-Swap Drag Reorder, Text Actions, Real Thumbnails)

/// Pure Plan-A displacement math for live-swap vertical drag reordering inside `OrbitMacComposerQueueStripView`.
/// Keeps `ForEach` view identity stable during an active drag so SwiftUI never cancels gestures or flickers,
/// while neighbors smoothly glide into vacated slots as the dragged row crosses each midpoint.
public enum OrbitMacQueuedReorderMath {
    public static let rowHeight: CGFloat = 28
    public static let rowSpacing: CGFloat = 2
    public static let rowPitch: CGFloat = rowHeight + rowSpacing

    public static func clampDelta(
        _ delta: CGFloat,
        fromIndex: Int,
        count: Int,
        rowPitch: CGFloat = rowPitch
    ) -> CGFloat {
        guard count > 1, fromIndex >= 0, fromIndex < count, rowPitch > 0 else {
            return 0
        }
        let minDelta = -CGFloat(fromIndex) * rowPitch
        let maxDelta = CGFloat(count - 1 - fromIndex) * rowPitch
        return min(max(delta, minDelta), maxDelta)
    }

    public static func targetIndex(
        fromIndex: Int,
        translationY: CGFloat,
        count: Int,
        rowPitch: CGFloat = rowPitch
    ) -> Int {
        guard count > 1, fromIndex >= 0, fromIndex < count, rowPitch > 0 else {
            return max(0, min(fromIndex, max(0, count - 1)))
        }
        let clamped = clampDelta(translationY, fromIndex: fromIndex, count: count, rowPitch: rowPitch)
        let slotShift = Int((clamped / rowPitch).rounded())
        return min(max(0, fromIndex + slotShift), count - 1)
    }

    public static func neighborOffset(
        index: Int,
        fromIndex: Int,
        overIndex: Int,
        rowPitch: CGFloat = rowPitch
    ) -> CGFloat {
        guard index != fromIndex, fromIndex != overIndex else { return 0 }
        if fromIndex < overIndex, index > fromIndex, index <= overIndex {
            return -rowPitch
        }
        if fromIndex > overIndex, index >= overIndex, index < fromIndex {
            return rowPitch
        }
        return 0
    }

    public static func reordered<T>(_ items: [T], fromIndex: Int, toIndex: Int) -> [T] {
        guard fromIndex != toIndex,
              items.indices.contains(fromIndex),
              items.indices.contains(toIndex) else {
            return items
        }
        var copy = items
        let moved = copy.remove(at: fromIndex)
        copy.insert(moved, at: toIndex)
        return copy
    }
}

private struct OrbitQueuedDragSession: Equatable {
    let queueId: String
    let fromIndex: Int
    var overIndex: Int
    var translationY: CGFloat
    var isSettling: Bool = false
}

public struct OrbitMacComposerQueueStripView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let hostId: String
    public let agentId: String
    public let queuedPrompts: [FfiQueuedPrompt]

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var optimisticOrder: [FfiQueuedPrompt]? = nil
    @State private var dragSession: OrbitQueuedDragSession? = nil
    @State private var dragEpoch: UInt64 = 0
    @State private var pendingSettleOrder: [FfiQueuedPrompt]? = nil

    private static let dragCoordinateSpaceName = "orbitQueueShelfSpace"

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hostId: String,
        agentId: String,
        queuedPrompts: [FfiQueuedPrompt]
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
        self.queuedPrompts = queuedPrompts
    }

    private var displayItems: [FfiQueuedPrompt] {
        optimisticOrder ?? queuedPrompts
    }

    public var body: some View {
        let items = displayItems
        if items.isEmpty {
            EmptyView()
        } else {
            let palette = preferences.resolvedPalette(for: colorScheme)
            let canDrag = items.count > 1
            let hideSteer = store.isActiveSessionPersonalRouter
            let isAnyDragging = dragSession != nil
            let isLocalHost = store.isHostLocal(hostId)
            let resolvedCwd = store.activeCwd
            let core = store.session?.core

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitMacQueuedReorderMath.rowSpacing) {
                    ForEach(Array(items.enumerated()), id: \.element.queueId) { idx, item in
                        let isDragged = dragSession?.queueId == item.queueId
                        let isSettling = isDragged && (dragSession?.isSettling == true)
                        let rowOffsetY: CGFloat = {
                            guard let session = dragSession else { return 0 }
                            if session.queueId == item.queueId {
                                return session.translationY
                            }
                            return OrbitMacQueuedReorderMath.neighborOffset(
                                index: idx,
                                fromIndex: session.fromIndex,
                                overIndex: session.overIndex
                            )
                        }()

                        OrbitMacQueuedPromptRowView(
                            item: item,
                            hostId: hostId,
                            cwd: resolvedCwd,
                            isLocalHost: isLocalHost,
                            core: core,
                            canDrag: canDrag,
                            canMoveUp: idx > 0,
                            canMoveDown: idx < items.count - 1,
                            hideSteer: hideSteer,
                            isDragged: isDragged,
                            isSettling: isSettling,
                            isAnyDragging: isAnyDragging,
                            palette: palette,
                            dragCoordinateSpaceName: Self.dragCoordinateSpaceName,
                            onDragChanged: { rawTranslationY in
                                handleDragChanged(queueId: item.queueId, rawTranslationY: rawTranslationY)
                            },
                            onDragEnded: { rawTranslationY in
                                handleDragEnded(queueId: item.queueId, rawTranslationY: rawTranslationY)
                            },
                            onOpenImageGallery: { entries, initialIndex in
                                store.openMediaGallery(entries: entries, initialIndex: initialIndex)
                            },
                            onSteer: {
                                store.steerQueuedPrompt(hostId: hostId, agentId: agentId, queueId: item.queueId)
                            },
                            onEdit: {
                                store.editQueuedPrompt(hostId: hostId, agentId: agentId, item: item)
                            },
                            onRemove: {
                                store.removeQueuedPrompt(hostId: hostId, agentId: agentId, queueId: item.queueId)
                            },
                            onMoveUp: {
                                moveItem(fromIndex: idx, toIndex: idx - 1)
                            },
                            onMoveDown: {
                                moveItem(fromIndex: idx, toIndex: idx + 1)
                            }
                        )
                        .offset(y: rowOffsetY)
                        .zIndex(isDragged ? 10 : 0)
                        .animation(
                            isDragged
                                ? nil
                                : OrbitMotion.resolve(
                                    .interactiveSpring(response: 0.20, dampingFraction: 0.86),
                                    reduceMotion: reduceMotion
                                ),
                            value: dragSession?.overIndex
                        )
                    }
                }
                .coordinateSpace(name: Self.dragCoordinateSpaceName)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 156)
            .orbitLiquidGlassSurface(cornerRadius: 16)
            .environment(\.orbitPalette, palette)
            .onChange(of: queuedPrompts) { _, updated in
                if let session = dragSession {
                    let currentIds = Set(displayItems.map(\.queueId))
                    let updatedIds = Set(updated.map(\.queueId))
                    if currentIds != updatedIds || session.isSettling {
                        dragEpoch &+= 1
                        dragSession = nil
                        pendingSettleOrder = nil
                        optimisticOrder = nil
                    }
                } else {
                    optimisticOrder = nil
                }
            }
        }
    }

    private func flushPendingSettleIfNeeded() {
        guard let pending = pendingSettleOrder else { return }
        pendingSettleOrder = nil
        dragEpoch &+= 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            optimisticOrder = pending
            dragSession = nil
        }
        store.reorderQueuedPrompts(
            hostId: hostId,
            agentId: agentId,
            orderedIds: pending.map(\.queueId)
        )
    }

    private func handleDragChanged(queueId: String, rawTranslationY: CGFloat) {
        if dragSession?.isSettling == true {
            flushPendingSettleIfNeeded()
        }
        let items = displayItems
        guard items.count > 1 else { return }

        if var active = dragSession, active.queueId == queueId {
            let clamped = OrbitMacQueuedReorderMath.clampDelta(
                rawTranslationY,
                fromIndex: active.fromIndex,
                count: items.count
            )
            let nextOver = OrbitMacQueuedReorderMath.targetIndex(
                fromIndex: active.fromIndex,
                translationY: clamped,
                count: items.count
            )
            active.translationY = clamped
            active.overIndex = nextOver
            dragSession = active
            return
        }

        guard let startIdx = items.firstIndex(where: { $0.queueId == queueId }) else { return }
        dragEpoch &+= 1
        let clamped = OrbitMacQueuedReorderMath.clampDelta(
            rawTranslationY,
            fromIndex: startIdx,
            count: items.count
        )
        let nextOver = OrbitMacQueuedReorderMath.targetIndex(
            fromIndex: startIdx,
            translationY: clamped,
            count: items.count
        )
        dragSession = OrbitQueuedDragSession(
            queueId: queueId,
            fromIndex: startIdx,
            overIndex: nextOver,
            translationY: clamped,
            isSettling: false
        )
    }

    private func handleDragEnded(queueId: String, rawTranslationY: CGFloat) {
        guard var session = dragSession, session.queueId == queueId else { return }
        let items = displayItems
        let clamped = OrbitMacQueuedReorderMath.clampDelta(
            rawTranslationY,
            fromIndex: session.fromIndex,
            count: items.count
        )
        let targetIdx = OrbitMacQueuedReorderMath.targetIndex(
            fromIndex: session.fromIndex,
            translationY: clamped,
            count: items.count
        )
        session.overIndex = targetIdx

        let epoch = dragEpoch &+ 1
        dragEpoch = epoch

        if targetIdx != session.fromIndex {
            let reorderedItems = OrbitMacQueuedReorderMath.reordered(
                items,
                fromIndex: session.fromIndex,
                toIndex: targetIdx
            )
            let orderedIds = reorderedItems.map(\.queueId)
            let settleDelta = CGFloat(targetIdx - session.fromIndex) * OrbitMacQueuedReorderMath.rowPitch

            if reduceMotion {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    optimisticOrder = reorderedItems
                    dragSession = nil
                    pendingSettleOrder = nil
                }
                store.reorderQueuedPrompts(hostId: hostId, agentId: agentId, orderedIds: orderedIds)
                return
            }

            pendingSettleOrder = reorderedItems
            withAnimation(.easeOut(duration: 0.13)) {
                session.translationY = settleDelta
                session.isSettling = true
                dragSession = session
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 135_000_000)
                guard dragEpoch == epoch, pendingSettleOrder != nil else { return }
                pendingSettleOrder = nil
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    optimisticOrder = reorderedItems
                    dragSession = nil
                }
                store.reorderQueuedPrompts(hostId: hostId, agentId: agentId, orderedIds: orderedIds)
            }
        } else {
            pendingSettleOrder = nil
            if reduceMotion {
                dragSession = nil
                return
            }
            withAnimation(.easeOut(duration: 0.12)) {
                session.translationY = 0
                session.isSettling = true
                dragSession = session
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 125_000_000)
                guard dragEpoch == epoch else { return }
                dragSession = nil
            }
        }
    }

    private func moveItem(fromIndex: Int, toIndex: Int) {
        let items = displayItems
        guard fromIndex != toIndex,
              items.indices.contains(fromIndex),
              items.indices.contains(toIndex) else {
            return
        }
        let reorderedItems = OrbitMacQueuedReorderMath.reordered(items, fromIndex: fromIndex, toIndex: toIndex)
        optimisticOrder = reorderedItems
        store.reorderQueuedPrompts(
            hostId: hostId,
            agentId: agentId,
            orderedIds: reorderedItems.map(\.queueId)
        )
    }
}

private struct OrbitMacQueuedImageThumbView: View {
    let badge: FfiPromptBadge
    let hostId: String
    let cwd: String
    let isLocalHost: Bool
    let core: OrbitMobileCore?
    let overflowCount: Int
    let tooltip: String
    let palette: OrbitPalette
    let onTap: (() -> Void)?

    @State private var loadedImage: NSImage? = nil

    private var trimmedPath: String {
        (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var cacheKey: String {
        "\(hostId)::\(trimmedPath)"
    }

    private var resolvedImage: NSImage? {
        if let loadedImage { return loadedImage }
        guard !trimmedPath.isEmpty else { return nil }
        return OrbitMacComposerThumbnailCache.shared.image(forKey: cacheKey)
    }

    var body: some View {
        let content = ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(palette.recessed)

            if let image = resolvedImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 20, height: 20)
                    .clipped()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }

            if overflowCount > 0 {
                Color.black.opacity(0.55)
                Text("+\(overflowCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white)
            }
        }
        .frame(width: 20, height: 20)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .help(tooltip)
        .task(id: "\(hostId)::\(cwd)::\(trimmedPath)") {
            await loadThumbnailIfNeeded()
        }

        if let onTap, !trimmedPath.isEmpty {
            Button(action: onTap) {
                content
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
        } else {
            content
        }
    }

    private func loadThumbnailIfNeeded() async {
        let path = trimmedPath
        guard !path.isEmpty else {
            loadedImage = nil
            return
        }
        let key = "\(hostId)::\(path)"
        if let cached = OrbitMacComposerThumbnailCache.shared.image(forKey: key) {
            loadedImage = cached
            return
        }
        if isLocalHost, FileManager.default.fileExists(atPath: path) {
            let localImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(
                    fromFileURL: URL(fileURLWithPath: path),
                    maxPixelSize: 64
                )
            }.value
            if let localImg {
                OrbitMacComposerThumbnailCache.shared.store(localImg, forKey: key)
                loadedImage = localImg
                return
            }
        }
        guard let core, !hostId.isEmpty else { return }
        let resolvedCwd = cwd.isEmpty ? "~" : cwd
        do {
            let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.resolveMediaUrl(hostId: hostId, cwd: resolvedCwd, path: path)
            }
            guard let url = URL(string: resolved.url) else { return }
            let (data, _) = try await URLSession.shared.data(from: url)
            let remoteImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data, maxPixelSize: 64)
            }.value
            if let remoteImg {
                OrbitMacComposerThumbnailCache.shared.store(remoteImg, forKey: key)
                loadedImage = remoteImg
            }
        } catch {
            // Keep placeholder icon gracefully on transient network/media failures.
        }
    }
}

private struct OrbitQueuedTextActionButton: View {
    let title: String
    let tooltip: String
    let baseColor: Color
    let hoverColor: Color
    let hoverBackground: Color
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isHovered ? hoverColor : baseColor)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    isHovered ? hoverBackground : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

private struct OrbitMacQueuedPromptRowView: View {
    let item: FfiQueuedPrompt
    let hostId: String
    let cwd: String
    let isLocalHost: Bool
    let core: OrbitMobileCore?
    let canDrag: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let hideSteer: Bool
    let isDragged: Bool
    let isSettling: Bool
    let isAnyDragging: Bool
    let palette: OrbitPalette
    let dragCoordinateSpaceName: String
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void
    let onOpenImageGallery: ([(pathOrUrl: String, alt: String, mediaKind: String)], Int) -> Void
    let onSteer: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let imageBadges = item.badges.filter { $0.kind == "image" }
        let otherBadges = item.badges.filter { $0.kind != "image" }
        let visibleImages = Array(imageBadges.prefix(3))
        let extraImages = max(0, imageBadges.count - visibleImages.count)
        let visibleBadges = Array(otherBadges.prefix(2))
        let extraBadges = max(0, otherBadges.count - visibleBadges.count)
        let trimmedText = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        let showGrip = canDrag && (isDragged || (isHovered && !isAnyDragging))
        let galleryEntries: [(pathOrUrl: String, alt: String, mediaKind: String)] = imageBadges.compactMap { badge in
            let path = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return (pathOrUrl: path, alt: badge.label, mediaKind: "image")
        }

        HStack(spacing: 6) {
            // Draggable leading & content region (single-item queues disable drag completely)
            leadingContent(
                imageBadges: imageBadges,
                visibleImages: visibleImages,
                extraImages: extraImages,
                visibleBadges: visibleBadges,
                extraBadges: extraBadges,
                trimmedText: trimmedText,
                showGrip: showGrip,
                galleryEntries: galleryEntries
            )
            .orbitGrabCursor(enabled: canDrag, isDragging: isDragged && !isSettling)
            .modifier(
                OrbitOptionalVerticalDragModifier(
                    enabled: canDrag,
                    coordinateSpaceName: dragCoordinateSpaceName,
                    onChanged: onDragChanged,
                    onEnded: onDragEnded
                )
            )

            // Right Action Cluster: plain-text [Steer] [Edit] + compact [✕]
            HStack(spacing: 2) {
                if !hideSteer {
                    OrbitQueuedTextActionButton(
                        title: OrbitL10n.tr("composer.steerAction", defaultValue: "Steer"),
                        tooltip: OrbitL10n.tr("Steer active agent immediately with this queued prompt"),
                        baseColor: palette.fgSecondary,
                        hoverColor: palette.fgPrimary,
                        hoverBackground: palette.subtleFill,
                        action: onSteer
                    )
                }

                OrbitQueuedTextActionButton(
                    title: OrbitL10n.tr("Edit"),
                    tooltip: OrbitL10n.tr("Edit queued prompt in composer"),
                    baseColor: palette.fgMuted,
                    hoverColor: palette.fgPrimary,
                    hoverBackground: palette.subtleFill,
                    action: onEdit
                )

                OrbitShelfIconButton(
                    symbol: "xmark",
                    tooltip: OrbitL10n.tr("Remove from queue"),
                    disabled: false,
                    action: onRemove
                )
                .orbitPointingHandCursor()
            }
            .opacity(isAnyDragging ? 0.45 : 1.0)
            .allowsHitTesting(!isAnyDragging)
        }
        .padding(.horizontal, 7)
        .frame(height: OrbitMacQueuedReorderMath.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    isDragged
                        ? palette.elevated
                        : ((isHovered && !isAnyDragging) ? palette.subtleFill.opacity(0.85) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isDragged ? palette.borderDefault : Color.clear,
                    lineWidth: 0.5
                )
        )
        .scaleEffect(isDragged && !isSettling ? 1.01 : 1.0)
        .shadow(
            color: isDragged
                ? Color.black.opacity(palette.isDark ? 0.34 : 0.14)
                : Color.clear,
            radius: isDragged ? 8 : 0,
            x: 0,
            y: isDragged ? 3 : 0
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            if !hideSteer {
                Button {
                    onSteer()
                } label: {
                    Label(OrbitL10n.tr("composer.steerAction", defaultValue: "Steer"), systemImage: "bolt.fill")
                }
            }
            Button {
                onEdit()
            } label: {
                Label(OrbitL10n.tr("Edit in Composer"), systemImage: "pencil")
            }
            if canDrag {
                Divider()
                Button {
                    onMoveUp()
                } label: {
                    Label(OrbitL10n.tr("Move Up"), systemImage: "arrow.up")
                }
                .disabled(!canMoveUp)
                Button {
                    onMoveDown()
                } label: {
                    Label(OrbitL10n.tr("Move Down"), systemImage: "arrow.down")
                }
                .disabled(!canMoveDown)
            }
            Divider()
            Button(role: .destructive) {
                onRemove()
            } label: {
                Label(OrbitL10n.tr("Remove"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func leadingContent(
        imageBadges: [FfiPromptBadge],
        visibleImages: [FfiPromptBadge],
        extraImages: Int,
        visibleBadges: [FfiPromptBadge],
        extraBadges: Int,
        trimmedText: String,
        showGrip: Bool,
        galleryEntries: [(pathOrUrl: String, alt: String, mediaKind: String)]
    ) -> some View {
        HStack(spacing: 6) {
            // Static arrow when single-item; crossfade to drag grip on hover/drag when multi-item
            ZStack {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
                    .opacity(showGrip ? 0 : 1)
                if canDrag {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isDragged ? palette.fgPrimary : palette.fgSecondary)
                        .opacity(showGrip ? 1 : 0)
                }
            }
            .frame(width: 14, height: 14)

            // Real 20×20 inline image thumbnails (up to 3 + overflow badge, click to Lightbox preview)
            if !visibleImages.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(visibleImages.enumerated()), id: \.offset) { idx, badge in
                        let isLastOverflow = idx == visibleImages.count - 1 && extraImages > 0
                        let badgePath = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let galleryIdx = galleryEntries.firstIndex(where: { $0.pathOrUrl == badgePath }) ?? 0
                        OrbitMacQueuedImageThumbView(
                            badge: badge,
                            hostId: hostId,
                            cwd: cwd,
                            isLocalHost: isLocalHost,
                            core: core,
                            overflowCount: isLastOverflow ? extraImages : 0,
                            tooltip: isLastOverflow
                                ? OrbitL10n.fmt("%d images", imageBadges.count)
                                : badge.label,
                            palette: palette,
                            onTap: galleryEntries.isEmpty
                                ? nil
                                : { onOpenImageGallery(galleryEntries, galleryIdx) }
                        )
                    }
                }
            }

            // Directive & context badges (up to 2 + overflow)
            ForEach(Array(visibleBadges.enumerated()), id: \.offset) { _, badge in
                HStack(spacing: 3) {
                    if let symbol = badgeSymbol(for: badge) {
                        Image(systemName: symbol)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Text(badge.label)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .frame(maxWidth: trimmedText.isEmpty ? 156 : 112)
            }

            if extraBadges > 0 {
                Text("+\(extraBadges)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            // Truncated queued prompt text
            if !trimmedText.isEmpty {
                Text(trimmedText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(trimmedText)
            } else if !imageBadges.isEmpty {
                Text(
                    imageBadges.count == 1
                        ? OrbitL10n.tr("1 image")
                        : OrbitL10n.fmt("%d images", imageBadges.count)
                )
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func badgeSymbol(for badge: FfiPromptBadge) -> String? {
        switch badge.kind {
        case "slash":
            return OrbitSlashCommandLogic.sfSymbolName(id: OrbitSlashCommandLogic.normalizeDirectiveLabel(badge.label))
        case "skill": return "sparkles"
        case "command": return "terminal"
        case "folder": return "folder"
        case "pr": return "arrow.triangle.pull"
        case "web": return "globe"
        case "file": return "doc.text"
        default: return nil
        }
    }
}

private struct OrbitOptionalVerticalDragModifier: ViewModifier {
    let enabled: Bool
    let coordinateSpaceName: String
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named(coordinateSpaceName))
                    .onChanged { value in
                        onChanged(value.translation.height)
                    }
                    .onEnded { value in
                        onEnded(value.translation.height)
                    }
            )
        } else {
            content
        }
    }
}
