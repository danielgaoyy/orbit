import SwiftUI

struct DirectoryBrowserSheet: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var manualPathInput = ""
    @State private var isEditingPath = false
    @State private var filterQuery = ""
    @State private var showHiddenDirectories = false
    @State private var didRequestInitialListing = false
    @State private var pendingPathRequest: ManualPathRequest?

    private struct ManualPathRequest: Equatable {
        let id = UUID()
        let path: String
        let scope: OrbitHostRequestScope
        let baseline: FfiDirectoryListing?
    }
    @State private var manualPathError: String? = nil
    @State private var activeRequestScope: OrbitHostRequestScope? = nil
    @FocusState private var isPathFieldFocused: Bool

    private var targetHostId: String? {
        let explicit = store.directoryBrowserHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return store.selectedHostId
    }

    private var targetHost: FfiHostCard? {
        guard let hid = targetHostId else { return nil }
        return store.hosts.first(where: { $0.hostId == hid })
    }

    private var targetHostDetail: FfiHostDetail? {
        guard let hid = targetHostId else { return nil }
        return store.detail(forHostId: hid)
    }

    private var listing: FfiDirectoryListing? {
        targetHostDetail?.directoryListing
    }

    private var initialTargetCwd: String {
        if targetHostId == store.selectedHostId {
            return store.activeCwd
        }
        return listing?.currentPath ?? "~"
    }

    private var currentPath: String {
        let raw = listing?.currentPath ?? initialTargetCwd
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "~" : trimmed
    }

    private var currentFolderName: String {
        if currentPath == "~" || currentPath == "/" {
            return currentPath
        }
        let name = OrbitFormatters.shortPath(currentPath)
        return name.isEmpty ? currentPath : name
    }

    private var normalizedFilter: String {
        filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var hiddenDirectoryCount: Int {
        (listing?.entries ?? []).filter { $0.name.hasPrefix(".") }.count
    }

    private var filteredEntries: [FfiDirectoryEntry] {
        let entries = listing?.entries ?? []
        let includeHidden = showHiddenDirectories || normalizedFilter.hasPrefix(".")
        let visible = includeHidden ? entries : entries.filter { !$0.name.hasPrefix(".") }
        guard !normalizedFilter.isEmpty else { return visible }
        return visible.filter { $0.name.lowercased().contains(normalizedFilter) }
    }

    private var filteredRepos: [FfiDiscoveredProject] {
        let repos = (targetHostDetail?.discoveredProjects ?? []).filter {
            !$0.path.contains("/worktrees/")
        }
        guard !normalizedFilter.isEmpty else { return repos }
        return repos.filter {
            $0.name.lowercased().contains(normalizedFilter)
                || $0.path.lowercased().contains(normalizedFilter)
                || ($0.gitBranch?.lowercased().contains(normalizedFilter) ?? false)
        }
    }

    private var pinnedProjectForCurrentPath: FfiClientProject? {
        guard let hostId = targetHostId else { return nil }
        return store.projects.first { proj in
            proj.hostId == hostId
                && proj.directories.contains { OrbitFormatters.arePathsEquivalent($0, currentPath) }
        }
    }

    private struct BreadcrumbSegment: Identifiable, Equatable {
        let id: String
        let label: String
        let targetPath: String
        let isEllipsis: Bool
    }

    private var breadcrumbSegments: [BreadcrumbSegment] {
        let trimmed = currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" {
            return [BreadcrumbSegment(id: "root_~", label: "~", targetPath: "~", isEllipsis: false)]
        }
        if trimmed == "/" {
            return [BreadcrumbSegment(id: "root_/", label: "/", targetPath: "/", isEllipsis: false)]
        }

        let isAbsolute = trimmed.hasPrefix("/")
        let parts = trimmed.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        var segments: [BreadcrumbSegment] = []

        if isAbsolute {
            // Auto-collapse /Users/<name> or /home/<name> into clean ~ root (H-40)
            if parts.count >= 2 && (parts[0] == "Users" || parts[0] == "home") {
                let homePath = "/\(parts[0])/\(parts[1])"
                segments.append(BreadcrumbSegment(id: "home_\(homePath)", label: "~", targetPath: homePath, isEllipsis: false))
                var running = homePath
                for (idx, part) in parts.dropFirst(2).enumerated() {
                    running += "/\(part)"
                    segments.append(BreadcrumbSegment(id: "seg_\(idx)_\(running)", label: part, targetPath: running, isEllipsis: false))
                }
            } else {
                segments.append(BreadcrumbSegment(id: "root_/", label: "/", targetPath: "/", isEllipsis: false))
                var running = ""
                for (idx, part) in parts.enumerated() {
                    running += "/\(part)"
                    segments.append(BreadcrumbSegment(id: "seg_\(idx)_\(running)", label: part, targetPath: running, isEllipsis: false))
                }
            }
        } else {
            var running = ""
            for (idx, part) in parts.enumerated() {
                running = idx == 0 ? part : "\(running)/\(part)"
                segments.append(BreadcrumbSegment(id: "rel_\(idx)_\(running)", label: part, targetPath: running, isEllipsis: false))
            }
        }

        if segments.count > 4 {
            return [
                segments[0],
                BreadcrumbSegment(id: "ellipsis", label: "…", targetPath: "", isEllipsis: true),
                segments[segments.count - 2],
                segments[segments.count - 1]
            ]
        }
        return segments
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topNavigationControls

                let displayedError = manualPathError ?? store.lastError
                if let err = displayedError, !err.isEmpty {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(palette.danger)
                        Text(err)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(2)
                        Spacer()
                        Button {
                            manualPathError = nil
                            store.clearError()
                            submitManualPath()
                        } label: {
                            Text(OrbitL10n.tr("Retry"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, OrbitSpacing.xs + 2)
                    .background(palette.danger.opacity(0.10))
                }

                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                        foldersSection

                        if !filteredRepos.isEmpty {
                            repositoriesSection
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.top, OrbitSpacing.xs)
                    .padding(.bottom, OrbitSpacing.lg)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomActionDock
            }
            .navigationTitle(OrbitL10n.tr("Choose Workspace"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if store.hosts.count > 1, let hostName = targetHost?.displayName, !hostName.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        HStack(spacing: 5) {
                            if let state = targetHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 6, height: 6)
                            }
                            Text(hostName)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Close")) {
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgSecondary)
                }
            }
        }
        .onAppear {
            activeRequestScope = store.captureHostScope(hostId: targetHostId)
            manualPathInput = initialTargetCwd
            if !didRequestInitialListing {
                didRequestInitialListing = true
                if listing == nil {
                    browseDirectoryScoped(initialTargetCwd == "~" ? nil : initialTargetCwd)
                }
            }
        }
        .onChange(of: targetHostId) { _ in
            activeRequestScope = store.captureHostScope(hostId: targetHostId)
            pendingPathRequest = nil
            manualPathError = nil
            filterQuery = ""
            isEditingPath = false
            manualPathInput = initialTargetCwd
            browseDirectoryScoped(initialTargetCwd == "~" ? nil : initialTargetCwd)
        }
        .onChange(of: listing) { snapshot in
            guard let scope = activeRequestScope, store.isScopeCurrent(scope),
                  scope.hostId == targetHostId, let snapshot, !snapshot.currentPath.isEmpty else { return }

            if let request = pendingPathRequest {
                guard request.scope == scope, snapshot != request.baseline else { return }
                pendingPathRequest = nil
                if !Self.isRequestedPathSatisfied(requested: request.path, resolved: snapshot.currentPath) {
                    manualPathError = OrbitL10n.fmt("Directory not found: %@", request.path)
                    manualPathInput = request.path
                    isEditingPath = true
                    return
                }
            } else if isEditingPath {
                return
            }
            finishManualPath(snapshot.currentPath)
        }
        .task(id: pendingPathRequest?.id) {
            guard let request = pendingPathRequest else { return }
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            guard pendingPathRequest?.id == request.id else { return }
            pendingPathRequest = nil
            guard store.isScopeCurrent(request.scope), targetHostId == request.scope.hostId else { return }
            manualPathError = OrbitL10n.tr("The host did not confirm this directory. Try again.")
            isEditingPath = true
        }
    }

    private func finishManualPath(_ path: String) {
        pendingPathRequest = nil
        manualPathError = nil
        manualPathInput = path
        isEditingPath = false
    }

    private static func isRequestedPathSatisfied(requested: String, resolved: String) -> Bool {
        let normReq = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let normResp = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normResp.isEmpty else { return false }
        if normReq.isEmpty || normReq == "~" || normReq == "~/" {
            return true
        }
        if OrbitFormatters.arePathsEquivalent(normReq, normResp) {
            return true
        }
        let cleanReq = normReq.hasSuffix("/") && normReq.count > 1 ? String(normReq.dropLast()) : normReq
        let cleanResp = normResp.hasSuffix("/") && normResp.count > 1 ? String(normResp.dropLast()) : normResp
        if cleanReq == cleanResp {
            return true
        }
        if cleanReq.hasPrefix("~/") {
            let suffix = String(cleanReq.dropFirst(1))
            if cleanResp.hasSuffix(suffix) {
                return true
            }
        }
        if cleanReq.hasPrefix("/") {
            let standardizedReq = (cleanReq as NSString).standardizingPath
            if standardizedReq == cleanResp || OrbitFormatters.arePathsEquivalent(standardizedReq, cleanResp) {
                return true
            }
        }
        // `orbit-daemon` canonicalizes existing directories (resolving symlinks such as
        // `/tmp` -> `/private/tmp` or symlinked workspaces) and only falls back to the
        // remote home directory when the requested directory does not exist.
        let respCompact = OrbitFormatters.compactPath(cleanResp)
        let respLooksLikeHome = respCompact == "~" || cleanResp == "/root"
        return !respLooksLikeHome
    }

    private func browseDirectoryScoped(_ path: String?) {
        pendingPathRequest = nil
        activeRequestScope = store.captureHostScope(hostId: targetHostId)
        store.listRemoteDirectory(path, hostId: targetHostId)
    }

    // MARK: - Top Inline Breadcrumb Trail / Manual Path + Filter Controls (H-40)

    private var topNavigationControls: some View {
        VStack(spacing: OrbitSpacing.sm) {
            if isEditingPath {
                HStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "folder")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)

                    TextField("/path/to/workspace", text: $manualPathInput)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($isPathFieldFocused)
                        .onSubmit {
                            submitManualPath()
                        }

                    Button {
                        submitManualPath()
                    } label: {
                        Text(OrbitL10n.tr(pendingPathRequest == nil ? "Go" : "Waiting…"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(height: 30)
                            .background(palette.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(pendingPathRequest != nil)

                    Button {
                        pendingPathRequest = nil
                        isEditingPath = false
                        isPathFieldFocused = false
                        manualPathInput = currentPath
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Cancel path editing"))
                }
                .padding(.leading, OrbitSpacing.md)
                .padding(.trailing, OrbitSpacing.xs + 2)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .orbitGroupedInsetCard(cornerRadius: 12)
            } else {
                // Minimalist inline breadcrumb trail (NO left back button, NO segmented capsule pills,
                // single `/` separators, tappable ancestors, plain non-tappable current directory text).
                HStack(spacing: OrbitSpacing.xs) {
                    ZStack(alignment: .trailing) {
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 4) {
                                    ForEach(Array(breadcrumbSegments.enumerated()), id: \.element.id) { idx, seg in
                                        let isLast = idx == breadcrumbSegments.count - 1
                                        if idx > 0 && breadcrumbSegments[idx - 1].label != "/" {
                                            Text("/")
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted.opacity(0.55))
                                        }

                                        if seg.isEllipsis {
                                            Text(seg.label)
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .padding(.horizontal, 2)
                                                .id(seg.id)
                                        } else if isLast {
                                            Text(seg.label)
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                                .padding(.horizontal, 2)
                                                .id(seg.id)
                                        } else {
                                            Button {
                                                OrbitHaptics.trigger(.selection)
                                                filterQuery = ""
                                                browseDirectoryScoped(seg.targetPath)
                                            } label: {
                                                Text(seg.label)
                                                    .font(OrbitTypography.meta(.regular))
                                                    .foregroundStyle(palette.fgSecondary)
                                                    .lineLimit(1)
                                                    .padding(.horizontal, 4)
                                                    .frame(minHeight: 32)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .id(seg.id)
                                        }
                                    }
                                }
                                .padding(.trailing, OrbitSpacing.md)
                            }
                            .onAppear {
                                if let lastId = breadcrumbSegments.last?.id {
                                    proxy.scrollTo(lastId, anchor: .trailing)
                                }
                            }
                            .onChange(of: currentPath) { _ in
                                if let lastId = breadcrumbSegments.last?.id {
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                                        proxy.scrollTo(lastId, anchor: .trailing)
                                    }
                                }
                            }
                        }

                        LinearGradient(
                            colors: [palette.groupedCanvas.opacity(0), palette.groupedCanvas],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 18, height: 32)
                        .allowsHitTesting(false)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        OrbitHaptics.trigger(.selection)
                        manualPathInput = currentPath
                        isEditingPath = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                            isPathFieldFocused = true
                        }
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Enter path manually"))
                }
                .frame(minHeight: 34)
            }

            // Quiet single-line search bar + optional hidden-directory toggle
            HStack(spacing: OrbitSpacing.xs) {
                HStack(spacing: OrbitSpacing.xs + 2) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)

                    TextField(OrbitL10n.tr("Filter folders or repositories…"), text: $filterQuery)
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if !filterQuery.isEmpty {
                        Button {
                            filterQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Clear filter"))
                    }
                }
                .padding(.horizontal, OrbitSpacing.md)
                .frame(height: 38)
                .orbitGroupedInsetCard(cornerRadius: 12)

                if hiddenDirectoryCount > 0 {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        showHiddenDirectories.toggle()
                    } label: {
                        Text(showHiddenDirectories ? OrbitL10n.tr("Hide .") : OrbitL10n.fmt("+.%d", hiddenDirectoryCount))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(showHiddenDirectories ? palette.primary : palette.fgSecondary)
                            .padding(.horizontal, OrbitSpacing.sm + 2)
                            .frame(height: 38)
                            .background(
                                showHiddenDirectories ? palette.activeRowFill : palette.elevated,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        showHiddenDirectories
                            ? OrbitL10n.tr("Hide hidden directories")
                            : OrbitL10n.tr("Show hidden directories")
                    )
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.top, OrbitSpacing.sm)
        .padding(.bottom, OrbitSpacing.sm)
        .background(palette.groupedCanvas)
    }

    private func submitManualPath() {
        guard pendingPathRequest == nil else { return }
        let trimmed = manualPathInput.trimmingCharacters(in: .whitespacesAndNewlines)
        OrbitHaptics.trigger(.selection)
        filterQuery = ""
        manualPathError = nil
        guard let scope = store.captureHostScope(hostId: targetHostId) else {
            manualPathError = OrbitL10n.tr("No host connected")
            return
        }
        isPathFieldFocused = false

        activeRequestScope = scope
        let pathToFetch = trimmed.isEmpty || trimmed == "~" ? nil : trimmed
        if let pathToFetch, let path = listing?.currentPath,
           OrbitFormatters.arePathsEquivalent(pathToFetch, path)
            || (pathToFetch.hasPrefix("/") && (pathToFetch as NSString).standardizingPath == path) {
            // This path is already confirmed by the listing on screen. Refresh it in the background.
            finishManualPath(path)
        } else {
            pendingPathRequest = ManualPathRequest(path: trimmed, scope: scope, baseline: listing)
        }
        store.listRemoteDirectory(pathToFetch, hostId: scope.hostId)
    }

    // MARK: - Grouped Folders Section

    private var foldersSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            HStack {
                Text(OrbitL10n.tr("Folders"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                if let host = store.activeHost, store.hosts.count > 1 {
                    Text(host.displayName)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .padding(.horizontal, OrbitSpacing.xs)

            VStack(spacing: 0) {
                if listing == nil {
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                        Text(OrbitL10n.tr("Loading directory…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(minHeight: 48)
                } else if filteredEntries.isEmpty {
                    HStack {
                        Text(
                            normalizedFilter.isEmpty
                                ? OrbitL10n.tr("No subfolders in this directory")
                                : OrbitL10n.tr("No matching folders")
                        )
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                        Spacer()
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(minHeight: 48)
                } else {
                    ForEach(Array(filteredEntries.enumerated()), id: \.element.path) { idx, entry in
                        Button {
                            OrbitHaptics.trigger(.selection)
                            filterQuery = ""
                            browseDirectoryScoped(entry.path)
                        } label: {
                            HStack(spacing: OrbitSpacing.sm + 2) {
                                Image(systemName: entry.isGitRepo ? "arrow.triangle.branch" : "folder")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(entry.isGitRepo ? palette.primary : palette.fgSecondary)
                                    .frame(width: 20, alignment: .center)

                                Text(entry.name)
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if entry.isGitRepo {
                                    Text("git")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(palette.fgSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(palette.subtleFill, in: Capsule())
                                }

                                Spacer(minLength: OrbitSpacing.xs)

                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if idx < filteredEntries.count - 1 {
                            OrbitHairline()
                                .padding(.leading, 44)
                        }
                    }
                }
            }
            .orbitGroupedInsetCard(cornerRadius: 14)
        }
    }

    // MARK: - Grouped Discovered Repositories Section (1-Tap Direct Open)

    private var repositoriesSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.tr("Repositories"))
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, OrbitSpacing.xs)

            VStack(spacing: 0) {
                ForEach(Array(filteredRepos.enumerated()), id: \.element.path) { idx, repo in
                    let isCurrent = OrbitFormatters.arePathsEquivalent(repo.path, currentPath)
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.startNewSessionDraft(cwd: repo.path, hostId: targetHostId)
                        dismiss()
                    } label: {
                        HStack(spacing: OrbitSpacing.sm + 2) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(palette.primary)
                                .frame(width: 20, alignment: .center)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(repo.name)
                                    .font(OrbitTypography.subhead(isCurrent ? .semibold : .regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)

                                Text(OrbitFormatters.compactPath(repo.path))
                                    .font(OrbitTypography.code(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: OrbitSpacing.sm)

                            if let branch = repo.gitBranch, !branch.isEmpty {
                                Text(branch)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 110, alignment: .trailing)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 9)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < filteredRepos.count - 1 {
                        OrbitHairline()
                            .padding(.leading, 44)
                    }
                }
            }
            .orbitGroupedInsetCard(cornerRadius: 14)
        }
    }

    // MARK: - Sticky Bottom Thumb-Zone Action Dock

    private var bottomActionDock: some View {
        let pinnedProj = pinnedProjectForCurrentPath
        let isPinned = pinnedProj != nil

        return VStack(spacing: OrbitSpacing.sm) {
            OrbitHairline()

            VStack(spacing: OrbitSpacing.sm) {
                HStack(spacing: OrbitSpacing.xs) {
                    Image(systemName: "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitFormatters.compactPath(currentPath))
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 0)
                }

                HStack(spacing: OrbitSpacing.sm) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        if let existing = pinnedProj {
                            store.unpinProject(existing.projectId)
                        } else {
                            store.pinProject(
                                name: currentFolderName,
                                directories: [currentPath],
                                hostId: targetHostId
                            )
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isPinned ? "pin.fill" : "pin")
                                .font(.system(size: 13, weight: .medium))
                            Text(isPinned ? OrbitL10n.tr("Pinned") : OrbitL10n.tr("Pin"))
                                .font(OrbitTypography.subhead(.medium))
                        }
                        .foregroundStyle(isPinned ? palette.primary : palette.fgPrimary)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(height: OrbitSpacing.hitTarget)
                        .background(isPinned ? palette.activeRowFill : palette.elevated, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        OrbitHaptics.trigger(.action)
                        if pinnedProjectForCurrentPath == nil && currentPath != "~" {
                            store.addProjectDirectory(hostId: targetHostId, name: currentFolderName, path: currentPath)
                        }
                        store.startNewSessionDraft(cwd: currentPath, hostId: targetHostId)
                        dismiss()
                    } label: {
                        Text(OrbitL10n.fmt("Open %@", currentFolderName))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.onPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .background(palette.primary, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.bottom, OrbitSpacing.sm)
        }
        .background(palette.drawer)
    }
}
