import AppKit
import Foundation
import SwiftUI

// MARK: - Hero Launchpad Worktree Control, Data Builders & Pill Chrome

extension OrbitMacComposerHeroHeaderView {
    @ViewBuilder
    func worktreePickerControl(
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
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(gitInfo.effectiveUsingWorktree ? palette.fgPrimary : palette.fgMuted)
                    Text(labelText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(gitInfo.effectiveUsingWorktree ? palette.fgPrimary : palette.fgSecondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgFaint)
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .orbitPointingHandCursor()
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
            OrbitHeroHoverActionRow(isSelected: !gitInfo.effectiveUsingWorktree, cornerRadius: 8) {
                store.setDraftWorktreeConfig(useWorktree: false, repoPath: nil, branch: "")
                customBranchDraft = ""
                isWorktreePopoverOpen = false
            } content: { _ in
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(!gitInfo.effectiveUsingWorktree ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 16)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Local"))
                            .font(.system(size: 13, weight: .medium))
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
            }

            // Direct Git Worktree option
            if gitInfo.isDirectGitRepo {
                let isDirectWorktreeActive = gitInfo.effectiveUsingWorktree && gitInfo.selectedNestedRepo == nil
                OrbitHeroHoverActionRow(isSelected: isDirectWorktreeActive, cornerRadius: 8) {
                    store.setDraftWorktreeConfig(
                        useWorktree: true,
                        repoPath: nil,
                        branch: customBranchDraft
                    )
                } content: { _ in
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isDirectWorktreeActive ? palette.fgPrimary : palette.fgMuted)
                            .frame(width: 16)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OrbitL10n.tr("Worktree"))
                                .font(.system(size: 13, weight: .medium))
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
                }
            }

            // Optional custom worktree branch name when Worktree is active
            if gitInfo.effectiveUsingWorktree {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Branch Name (optional)"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField(OrbitL10n.tr("auto"), text: $customBranchDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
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
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 10)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(gitInfo.nestedGitRepos, id: \.path) { repo in
                            let isSelected = gitInfo.effectiveUsingWorktree
                                && store.composerParity.draftWorktreeRepoPath == repo.path
                            OrbitHeroHoverActionRow(isSelected: isSelected, cornerRadius: 7) {
                                store.setDraftWorktreeConfig(
                                    useWorktree: true,
                                    repoPath: repo.path,
                                    branch: customBranchDraft
                                )
                                isWorktreePopoverOpen = false
                            } content: { _ in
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
                                                .font(.system(size: 11, design: .monospaced))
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
                            }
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

    func buildHeroProjects(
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

    func computeDuplicateProjectNames(_ projects: [HeroProjectOption]) -> Set<String> {
        var counts: [String: Int] = [:]
        for p in projects {
            counts[p.name.lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.map(\.key))
    }

    func matchesDirectories(_ directories: [String], cwd: String) -> Bool {
        let normCwd = OrbitProjectMatcher.normalizeProjectPath(cwd)
        return directories.contains { OrbitProjectMatcher.normalizeProjectPath($0) == normCwd }
    }

    func resolveCuratedWorkspaces(hostId: String, cleanSelectedCwd: String) -> [FfiSidebarWorkspaceGroup] {
        guard let sidebar = store.fleet.sidebar else { return [] }
        guard let proj = sidebar.projects.first(where: {
            $0.hostId == hostId && matchesDirectories($0.directories.isEmpty ? [$0.primaryCwd] : $0.directories, cwd: cleanSelectedCwd)
        }) else {
            return []
        }
        return proj.workspaces.filter(\.isCurated)
    }

    func resolveGitEnvironment(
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

struct OrbitHeroHoverActionRow<Content: View>: View {
    let isSelected: Bool
    var cornerRadius: CGFloat = 7
    var tooltip: String? = nil
    let action: () -> Void
    @ViewBuilder let content: (_ isHovered: Bool) -> Content

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        let button = Button(action: action) {
            content(isHovered)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            isSelected
                                ? palette.activeRowFill
                                : (isHovered ? palette.subtleFill : Color.clear)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }

        if let tooltip, !tooltip.isEmpty {
            button.help(tooltip)
        } else {
            button
        }
    }
}

struct OrbitHeroPillChrome<Content: View>: View {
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
        .orbitPointingHandCursor()
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
