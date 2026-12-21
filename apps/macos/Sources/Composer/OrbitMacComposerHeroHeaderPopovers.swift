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
        VStack(alignment: .leading, spacing: 2) {
            // Local option
            OrbitHeroHoverActionRow(isSelected: !gitInfo.effectiveUsingWorktree, cornerRadius: 8) {
                store.setDraftWorktreeConfig(useWorktree: false, repoPath: nil, branch: "")
                isWorktreePopoverOpen = false
            } content: { _ in
                HStack(spacing: 8) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(!gitInfo.effectiveUsingWorktree ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 16)
                    Text(OrbitL10n.tr("Local"))
                        .font(.system(size: 12.5, weight: !gitInfo.effectiveUsingWorktree ? .semibold : .regular))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: 6)
                    if let branch = gitInfo.rootBranch, !branch.isEmpty {
                        Text(branch)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                            .lineLimit(1)
                            .frame(maxWidth: 92, alignment: .trailing)
                    }
                    if !gitInfo.effectiveUsingWorktree {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
            }

            // Direct Git Worktree option
            if gitInfo.isDirectGitRepo {
                let isDirectWorktreeActive = gitInfo.effectiveUsingWorktree && gitInfo.selectedNestedRepo == nil
                OrbitHeroHoverActionRow(isSelected: isDirectWorktreeActive, cornerRadius: 8) {
                    store.setDraftWorktreeConfig(
                        useWorktree: true,
                        repoPath: nil,
                        branch: ""
                    )
                    isWorktreePopoverOpen = false
                } content: { _ in
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isDirectWorktreeActive ? palette.fgPrimary : palette.fgMuted)
                            .frame(width: 16)
                        Text(OrbitL10n.tr("Worktree"))
                            .font(.system(size: 12.5, weight: isDirectWorktreeActive ? .semibold : .regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: 6)
                        if isDirectWorktreeActive {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                }
            }

            // Nested Git Repos sub-selector
            if !gitInfo.nestedGitRepos.isEmpty {
                OrbitHeroPopoverDivider()
                    .padding(.vertical, 4)

                Text(
                    gitInfo.isDirectGitRepo
                        ? OrbitL10n.tr("Nested Git Repositories")
                        : OrbitL10n.tr("Project Git Repositories")
                )
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.fgFaint)
                .padding(.horizontal, 9)
                .padding(.bottom, 2)

                OrbitPopoverAdaptiveList(
                    itemCount: gitInfo.nestedGitRepos.count,
                    maxVisibleItems: 5,
                    maxHeight: 168
                ) {
                    ForEach(gitInfo.nestedGitRepos, id: \.path) { repo in
                        let isSelected = gitInfo.effectiveUsingWorktree
                            && store.composerParity.draftWorktreeRepoPath == repo.path
                        OrbitHeroHoverActionRow(isSelected: isSelected, cornerRadius: 8) {
                            store.setDraftWorktreeConfig(
                                useWorktree: true,
                                repoPath: repo.path,
                                branch: ""
                            )
                            isWorktreePopoverOpen = false
                        } content: { _ in
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                                    .frame(width: 15)
                                Text(repo.relativePath.isEmpty ? repo.name : repo.relativePath)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                if let branch = repo.gitBranch, !branch.isEmpty {
                                    Text(branch)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                        .lineLimit(1)
                                }
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                        }
                    }
                }
            }
        }
        .padding(6)
        .frame(width: 264)
    }

    // MARK: - Live Git Branch Switcher Pill (Raycast Agents Parity)

    func branchPickerControl(
        hostId: String,
        repoPath: String,
        gitInfo: ResolvedGitEnvironment,
        palette: OrbitPalette
    ) -> some View {
        let cachedBranches = store.gitBranches(hostId: hostId, cwd: repoPath)
        let currentFromList = cachedBranches.first(where: \.isCurrent)?.name
        let branchLabel = (currentFromList?.isEmpty == false ? currentFromList : gitInfo.activeBranch)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? OrbitL10n.tr("Branch")

        return Button {
            isBranchPopoverOpen.toggle()
        } label: {
            OrbitHeroPillChrome {
                if isSwitchingBranch {
                    OrbitMacActivitySpinner(.inline)
                        .frame(width: 12, height: 12)
                } else {
                    OrbitLucideIcon(.gitBranch, size: 12)
                        .foregroundStyle(palette.fgMuted)
                }
                Text(branchLabel)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 152, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isSwitchingBranch)
        .orbitPointingHandCursor(!isSwitchingBranch)
        .help(
            gitInfo.effectiveUsingWorktree
                ? OrbitL10n.tr("Base branch")
                : OrbitL10n.tr("Switch Branch")
        )
        .popover(isPresented: $isBranchPopoverOpen, arrowEdge: .bottom) {
            branchPickerPopoverContent(
                hostId: hostId,
                repoPath: repoPath,
                gitInfo: gitInfo,
                branches: cachedBranches,
                palette: palette
            )
            .environment(\.orbitPalette, palette)
        }
        .onChange(of: isBranchPopoverOpen) { _, open in
            if open {
                Task { @MainActor in
                    isLoadingBranches = true
                    defer { isLoadingBranches = false }
                    _ = await store.fetchGitBranches(hostId: hostId, cwd: repoPath)
                }
            } else {
                branchSearchQuery = ""
                newBranchDraft = ""
            }
        }
    }

    static func filterAndSortBranches(
        _ branches: [OrbitGitBranchRecord],
        query: String
    ) -> [OrbitGitBranchRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = trimmed.isEmpty
            ? branches
            : branches.filter { $0.name.lowercased().contains(trimmed) }
        return filtered.sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func branchPickerPopoverContent(
        hostId: String,
        repoPath: String,
        gitInfo: ResolvedGitEnvironment,
        branches: [OrbitGitBranchRecord],
        palette: OrbitPalette
    ) -> some View {
        let filtered = Self.filterAndSortBranches(branches, query: branchSearchQuery)
        let trimmedNewBranch = newBranchDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 4) {
            if branches.count >= 6 {
                OrbitHeroPopoverSearchField(
                    placeholder: OrbitL10n.tr("Filter branches…"),
                    text: $branchSearchQuery
                )
            }

            if isLoadingBranches && branches.isEmpty {
                HStack(spacing: 8) {
                    OrbitMacActivitySpinner(.inline)
                    Text(OrbitL10n.tr("Loading…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else if filtered.isEmpty {
                Text(OrbitL10n.tr("No matching branches"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            } else {
                OrbitPopoverAdaptiveList(
                    itemCount: filtered.count,
                    maxVisibleItems: 8,
                    maxHeight: 240
                ) {
                    ForEach(filtered, id: \.name) { branch in
                        let ownedByOtherWorktree = !branch.isCurrent
                            && (branch.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        OrbitHeroHoverActionRow(
                            isSelected: branch.isCurrent,
                            cornerRadius: 8,
                            tooltip: ownedByOtherWorktree ? branch.worktreePath : nil
                        ) {
                            guard !branch.isCurrent, !ownedByOtherWorktree else {
                                isBranchPopoverOpen = false
                                return
                            }
                            performBranchCheckout(
                                branch: branch.name,
                                create: false,
                                hostId: hostId,
                                repoPath: repoPath
                            )
                        } content: { _ in
                            HStack(spacing: 8) {
                                OrbitLucideIcon(.gitBranch, size: 11.5)
                                    .foregroundStyle(
                                        branch.isCurrent
                                            ? palette.fgPrimary
                                            : (ownedByOtherWorktree ? palette.fgFaint : palette.fgMuted)
                                    )
                                    .frame(width: 14)

                                Text(branch.name)
                                    .font(.system(size: 12, weight: branch.isCurrent ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(ownedByOtherWorktree ? palette.fgFaint : palette.fgPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer(minLength: 6)

                                if ownedByOtherWorktree {
                                    Text(OrbitL10n.tr("In worktree"))
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())
                                } else if branch.isCurrent {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                        }
                        .disabled(ownedByOtherWorktree)
                    }
                }
            }

            OrbitHeroPopoverDivider()

            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
                TextField(OrbitL10n.tr("New branch…"), text: $newBranchDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .onSubmit {
                        guard !trimmedNewBranch.isEmpty else { return }
                        performBranchCheckout(
                            branch: trimmedNewBranch,
                            create: true,
                            hostId: hostId,
                            repoPath: repoPath
                        )
                    }

                if !trimmedNewBranch.isEmpty {
                    Button {
                        performBranchCheckout(
                            branch: trimmedNewBranch,
                            create: true,
                            hostId: hostId,
                            repoPath: repoPath
                        )
                    } label: {
                        Text(OrbitL10n.tr("Create"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 8)
                            .frame(height: 20)
                            .background(palette.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSwitchingBranch)
                    .orbitPointingHandCursor(!isSwitchingBranch)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(6)
        .frame(width: 264)
    }

    private func performBranchCheckout(
        branch: String,
        create: Bool,
        hostId: String,
        repoPath: String
    ) {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSwitchingBranch else { return }
        isBranchPopoverOpen = false
        isSwitchingBranch = true
        Task { @MainActor in
            defer { isSwitchingBranch = false }
            _ = await store.checkoutGitBranch(
                branch: trimmed,
                create: create,
                hostId: hostId,
                cwd: repoPath
            )
        }
    }

    // MARK: - Hero Data Builders

    /// Filters out ephemeral system/temp directories and generic user folders (such as `/tmp`,
    /// `/private/tmp`, `/var/folders`, `~/Desktop`, `~/Downloads`, and worktrees) so discovered
    /// fallback lists from `~/.claude.json` or filesystem scans never pollute the project picker.
    static func isSystemOrTempProjectPath(_ rawPath: String) -> Bool {
        let norm = OrbitProjectMatcher.normalizeProjectPath(rawPath)
        if norm.isEmpty || norm == "~" || norm == "/" {
            return true
        }
        let lower = norm.lowercased()
        if lower.contains("/worktrees/") {
            return true
        }
        let blockedPrefixes = [
            "/tmp",
            "/private/tmp",
            "/var",
            "/private/var",
            "/system",
            "/library",
            "/applications",
            "/dev",
            "/proc",
        ]
        for prefix in blockedPrefixes {
            if lower == prefix || lower.hasPrefix(prefix + "/") {
                return true
            }
        }
        if lower == "~/desktop"
            || lower.hasPrefix("~/desktop/")
            || lower == "~/downloads"
            || lower.hasPrefix("~/downloads/") {
            return true
        }
        if let desktopRange = lower.range(of: "/desktop"),
           desktopRange.upperBound == lower.endIndex {
            let prefix = lower[..<desktopRange.lowerBound]
            if prefix.hasPrefix("/users/") || prefix.hasPrefix("/home/") {
                return true
            }
        }
        if let downloadsRange = lower.range(of: "/downloads"),
           downloadsRange.upperBound == lower.endIndex {
            let prefix = lower[..<downloadsRange.lowerBound]
            if prefix.hasPrefix("/users/") || prefix.hasPrefix("/home/") {
                return true
            }
        }
        return false
    }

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

        // 1. Primary source of truth (Codex & Raycast Agents parity): visible sidebar projects.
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

        // 2. Fallback ONLY when this host has zero visible sidebar projects yet (e.g., brand-new
        //    host setup). Exclude temp/system/Desktop/Downloads noise leaked by CLI configs.
        if items.isEmpty {
            for lp in sidebar?.launchpadProjects ?? [] {
                if !hostId.isEmpty && lp.hostId != hostId { continue }
                let norm = OrbitProjectMatcher.normalizeProjectPath(lp.path)
                if Self.isSystemOrTempProjectPath(norm) { continue }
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
        }

        // 3. Always keep the currently selected folder visible so picking a brand-new folder via
        //    `Add Folder…` stays selected even before the next sidebar refresh completes.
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

struct OrbitHeroPopoverSearchField: View {
    let placeholder: String
    @Binding var text: String
    var onSubmit: (() -> Void)? = nil
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgFaint)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgPrimary)
                .onSubmit { onSubmit?() }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .orbitPointingHandCursor()
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Avoids macOS 26/27 SwiftUI `NSPopover` height collapse when a `ScrollView` wrapping a
/// `LazyVStack` only specifies `.frame(maxHeight:)`: renders an unclipped `VStack` directly
/// when rows fit, and wraps in a `ScrollView` with an explicit `.frame(height: maxHeight)`
/// when content overflows.
struct OrbitPopoverAdaptiveList<Content: View>: View {
    let itemCount: Int
    var maxVisibleItems: Int = 8
    var maxHeight: CGFloat = 240
    /// Bleeds the scroll view horizontally into the popover's outer padding so the native overlay
    /// scrollbar hugs the popover's right edge while inner rows stay aligned with search/footer bars.
    var edgeBleedPadding: CGFloat = 6
    @ViewBuilder let content: () -> Content

    var body: some View {
        if itemCount <= maxVisibleItems {
            VStack(alignment: .leading, spacing: 1) {
                content()
            }
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    content()
                }
                .padding(.horizontal, edgeBleedPadding)
            }
            .orbitGlassScrollEdgeEffect(.vertical)
            .padding(.horizontal, -edgeBleedPadding)
            .frame(height: maxHeight)
        }
    }
}

struct OrbitHeroPopoverDivider: View {
    var body: some View {
        OrbitMacHairline()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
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
