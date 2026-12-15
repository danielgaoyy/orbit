import SwiftUI

struct DirectoryBrowserSheet: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var manualPathInput = ""
    @State private var isEditingPath = false
    @State private var filterQuery = ""
    @State private var showHiddenDirectories = false
    @State private var confirmedListing: FfiDirectoryListing?
    @State private var listingGeneration: UInt64 = 0
    @State private var isSubmittingManualPath = false
    @State private var manualPathError: String?
    @State private var browseTask: Task<Void, Never>?
    @State private var focusPathTask: Task<Void, Never>?
    @FocusState private var isPathFieldFocused: Bool

    private var targetHostId: String? {
        let explicit = store.directoryBrowserHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return store.selectedHostId
    }

    private func resolveInitialTargetCwd(listing: FfiDirectoryListing?) -> String {
        if targetHostId == store.selectedHostId {
            return store.activeCwd
        }
        return listing?.currentPath ?? "~"
    }

    private static func stripWindowsVerbatimPrefix(_ path: String) -> String {
        let uncPrefix = "\\\\?\\unc\\"
        if path.count >= uncPrefix.count,
           path.prefix(uncPrefix.count).lowercased() == uncPrefix {
            return "\\\\" + String(path.dropFirst(uncPrefix.count))
        }
        if path.hasPrefix("\\\\?\\") {
            return String(path.dropFirst(4))
        }
        return path
    }

    private static func isWorktreePath(_ path: String) -> Bool {
        OrbitPathLogic.normalizePath(path).lowercased().contains("/worktrees/")
    }

    private static func isWindowsDrivePath(_ path: String) -> Bool {
        let chars = Array(path)
        guard chars.count >= 2, chars[0].isLetter, chars[1] == ":" else { return false }
        return chars.count == 2 || chars[2] == "\\" || chars[2] == "/"
    }

    private static func isUncPath(_ path: String) -> Bool {
        path.hasPrefix("\\\\") || path.hasPrefix("//")
    }

    private func resolveCurrentPath(listing: FfiDirectoryListing?) -> String {
        let raw = listing?.currentPath ?? resolveInitialTargetCwd(listing: listing)
        let trimmed = Self.stripWindowsVerbatimPrefix(
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return trimmed.isEmpty ? "~" : trimmed
    }

    private func resolveFolderName(for path: String) -> String {
        let clean = Self.stripWindowsVerbatimPrefix(
            path.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if clean == "~" || clean == "/" || clean == "\\" {
            return clean
        }
        let chars = Array(clean)
        if chars.count == 2, chars[0].isLetter, chars[1] == ":" {
            return "\(clean)\\"
        }
        if chars.count == 3, chars[0].isLetter, chars[1] == ":", (chars[2] == "\\" || chars[2] == "/") {
            return clean
        }
        if Self.isUncPath(clean) {
            let parts = String(clean.dropFirst(2))
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            if parts.count == 2 {
                let sep = clean.hasPrefix("\\\\") ? "\\" : "/"
                return "\(sep)\(sep)\(parts[0])\(sep)\(parts[1])"
            }
        }
        let name = OrbitFormatters.shortPath(clean)
        return name.isEmpty ? clean : name
    }

    private func computeFilteredEntries(
        listing: FfiDirectoryListing?,
        filter: String
    ) -> [FfiDirectoryEntry] {
        let entries = listing?.entries ?? []
        let includeHidden = showHiddenDirectories || filter.hasPrefix(".")
        let visible = includeHidden ? entries : entries.filter { !$0.name.hasPrefix(".") }
        guard !filter.isEmpty else { return visible }
        return visible.filter { $0.name.lowercased().contains(filter) }
    }

    private func computeFilteredRepos(
        detail: FfiHostDetail?,
        filter: String
    ) -> [FfiDiscoveredProject] {
        let repos = (detail?.discoveredProjects ?? []).filter {
            !Self.isWorktreePath($0.path)
        }
        guard !filter.isEmpty else { return repos }
        return repos.filter {
            $0.name.lowercased().contains(filter)
                || $0.path.lowercased().contains(filter)
                || ($0.gitBranch?.lowercased().contains(filter) ?? false)
        }
    }

    private func pinnedProject(for path: String) -> FfiClientProject? {
        guard let hostId = targetHostId else { return nil }
        return store.projects.first { proj in
            proj.hostId == hostId
                && proj.directories.contains { OrbitPathLogic.areCanonicalPathsEqual($0, path) }
        }
    }

    private struct BreadcrumbSegment: Identifiable, Equatable {
        let id: String
        let label: String
        let targetPath: String
        let isEllipsis: Bool
    }

    private func computeBreadcrumbSegments(for path: String) -> [BreadcrumbSegment] {
        let trimmed = Self.stripWindowsVerbatimPrefix(
            path.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if trimmed.isEmpty || trimmed == "~" {
            return [BreadcrumbSegment(id: "root_~", label: "~", targetPath: "~", isEllipsis: false)]
        }
        if trimmed == "/" || trimmed == "\\" {
            return [BreadcrumbSegment(id: "root_/", label: "/", targetPath: "/", isEllipsis: false)]
        }

        var segments: [BreadcrumbSegment] = []

        if Self.isWindowsDrivePath(trimmed) {
            let chars = Array(trimmed)
            let drivePrefix = String(chars[0...1])
            let sep = trimmed.count == 2 || trimmed.contains("\\") ? "\\" : "/"
            let driveRoot = "\(drivePrefix)\(sep)"
            segments.append(BreadcrumbSegment(
                id: "drive_\(driveRoot)",
                label: driveRoot,
                targetPath: driveRoot,
                isEllipsis: false
            ))
            let rest = chars.count > 2 ? String(chars.dropFirst(2)) : ""
            let parts = rest
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            var running = drivePrefix
            for (idx, part) in parts.enumerated() {
                running += "\(sep)\(part)"
                segments.append(BreadcrumbSegment(
                    id: "seg_\(idx)_\(running)",
                    label: part,
                    targetPath: running,
                    isEllipsis: false
                ))
            }
        } else if Self.isUncPath(trimmed) {
            let sep = trimmed.hasPrefix("\\\\") ? "\\" : "/"
            let parts = String(trimmed.dropFirst(2))
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            if parts.count >= 2 {
                let shareRoot = "\(sep)\(sep)\(parts[0])\(sep)\(parts[1])"
                segments.append(BreadcrumbSegment(
                    id: "unc_\(shareRoot)",
                    label: shareRoot,
                    targetPath: shareRoot,
                    isEllipsis: false
                ))
                var running = shareRoot
                for (idx, part) in parts.dropFirst(2).enumerated() {
                    running += "\(sep)\(part)"
                    segments.append(BreadcrumbSegment(
                        id: "seg_\(idx)_\(running)",
                        label: part,
                        targetPath: running,
                        isEllipsis: false
                    ))
                }
            } else if let host = parts.first {
                let hostRoot = "\(sep)\(sep)\(host)"
                segments.append(BreadcrumbSegment(
                    id: "unc_\(hostRoot)",
                    label: hostRoot,
                    targetPath: hostRoot,
                    isEllipsis: false
                ))
            } else {
                segments.append(BreadcrumbSegment(id: "root_/", label: "/", targetPath: "/", isEllipsis: false))
            }
        } else if trimmed.hasPrefix("/") {
            let parts = trimmed
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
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
            let sep = trimmed.contains("\\") ? "\\" : "/"
            let parts = trimmed
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            var running = ""
            for (idx, part) in parts.enumerated() {
                running = idx == 0 ? part : "\(running)\(sep)\(part)"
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
        let hosts = store.hosts
        let activeHostId = targetHostId
        let activeHost = activeHostId.flatMap { hid in hosts.first(where: { $0.hostId == hid }) }
        let activeHostDetail = activeHostId.flatMap { store.detail(forHostId: $0) }
        let activeListing = confirmedListing ?? activeHostDetail?.directoryListing
        let resolvedCurrentPath = resolveCurrentPath(listing: activeListing)
        let resolvedFolderName = resolveFolderName(for: resolvedCurrentPath)
        let filter = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hiddenCount = (activeListing?.entries ?? []).filter { $0.name.hasPrefix(".") }.count
        let entries = computeFilteredEntries(listing: activeListing, filter: filter)
        let repos = computeFilteredRepos(detail: activeHostDetail, filter: filter)
        let crumbs = computeBreadcrumbSegments(for: resolvedCurrentPath)
        let compactHostLabel = activeHost.map { OrbitFormatters.compactHostLabel(for: $0, in: hosts) }
        let pinnedProj = pinnedProject(for: resolvedCurrentPath)
        let displayedError = manualPathError ?? store.lastError

        NavigationStack {
            VStack(spacing: 0) {
                topNavigationControls(crumbs: crumbs, currentPath: resolvedCurrentPath)

                if let err = displayedError, !err.isEmpty {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(palette.danger)
                            .accessibilityHidden(true)
                        Text(err)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(2)
                        Spacer(minLength: OrbitSpacing.xs)
                        Button {
                            OrbitHaptics.trigger(.selection)
                            manualPathError = nil
                            store.clearError()
                            if isEditingPath {
                                submitManualPath()
                            } else {
                                browseDirectoryScoped(resolvedCurrentPath == "~" ? nil : resolvedCurrentPath)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Retry"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, OrbitSpacing.xs)
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, OrbitSpacing.xs)
                    .background(palette.danger.opacity(0.10))
                }

                ScrollView(.vertical, showsIndicators: true) {
                    if !filter.isEmpty && activeListing != nil && entries.isEmpty && repos.isEmpty {
                        noFilterMatchesView
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.top, 48)
                    } else {
                        LazyVStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                            foldersSection(
                                listing: activeListing,
                                entries: entries,
                                hiddenCount: hiddenCount,
                                filter: filter
                            )

                            if !repos.isEmpty {
                                repositoriesSection(
                                    repos: repos,
                                    currentPath: resolvedCurrentPath
                                )
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.top, OrbitSpacing.xs)
                        .padding(.bottom, OrbitSpacing.lg)
                    }
                }
                .refreshable {
                    OrbitHaptics.trigger(.selection)
                    await OrbitSettingsRefreshHelper.settle {
                        await refreshDirectoryAsync(path: resolvedCurrentPath == "~" ? nil : resolvedCurrentPath)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomActionDock(
                    currentPath: resolvedCurrentPath,
                    folderName: resolvedFolderName,
                    pinnedProj: pinnedProj
                )
            }
            .navigationTitle(OrbitL10n.tr("Choose Workspace"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $filterQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(OrbitL10n.tr("Filter folders or repositories…"))
            )
            .toolbar {
                if hosts.count > 1, let hostLabel = compactHostLabel, !hostLabel.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        HStack(spacing: 5) {
                            if let state = activeHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }
                            Text(hostLabel)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(
                            activeHost.map { "\(hostLabel), \(OrbitFormatters.connectionLabel($0.connectionState))" }
                                ?? hostLabel
                        )
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
        }
        .onAppear {
            let initialListing = confirmedListing ?? targetHostId.flatMap { store.detail(forHostId: $0)?.directoryListing }
            let initialCwd = resolveInitialTargetCwd(listing: initialListing)
            manualPathInput = resolveCurrentPath(listing: initialListing)
            if initialListing == nil {
                browseDirectoryScoped(initialCwd == "~" ? nil : initialCwd)
            }
        }
        .onChange(of: targetHostId) { _ in
            browseTask?.cancel()
            browseTask = nil
            focusPathTask?.cancel()
            focusPathTask = nil
            listingGeneration &+= 1
            confirmedListing = nil
            isSubmittingManualPath = false
            manualPathError = nil
            filterQuery = ""
            isEditingPath = false
            let initialListing = targetHostId.flatMap { store.detail(forHostId: $0)?.directoryListing }
            let initialCwd = resolveInitialTargetCwd(listing: initialListing)
            manualPathInput = initialCwd
            browseDirectoryScoped(initialCwd == "~" ? nil : initialCwd)
        }
        .onDisappear {
            browseTask?.cancel()
            browseTask = nil
            focusPathTask?.cancel()
            focusPathTask = nil
            listingGeneration &+= 1
            isSubmittingManualPath = false
        }
    }

    @ViewBuilder
    private var noFilterMatchesView: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView {
                Label(OrbitL10n.tr("No matching results"), systemImage: "folder")
            } actions: {
                Button {
                    OrbitHaptics.trigger(.selection)
                    filterQuery = ""
                } label: {
                    Text(OrbitL10n.tr("Clear filter"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
            }
        } else {
            VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "folder")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("No matching results"))
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                Button {
                    OrbitHaptics.trigger(.selection)
                    filterQuery = ""
                } label: {
                    Text(OrbitL10n.tr("Clear filter"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
            }
            .padding(OrbitSpacing.xl)
            .frame(maxWidth: .infinity)
            .orbitGroupedInsetCard(cornerRadius: 14)
        }
    }

    private func finishManualPath(_ path: String) {
        manualPathError = nil
        manualPathInput = path
        isEditingPath = false
    }

    private static func isRequestedPathSatisfied(requested: String, resolved: String) -> Bool {
        let normReq = stripWindowsVerbatimPrefix(requested.trimmingCharacters(in: .whitespacesAndNewlines))
        let normResp = stripWindowsVerbatimPrefix(resolved.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !normResp.isEmpty else { return false }
        if normReq.isEmpty || normReq == "~" || normReq == "~/" || normReq == "~\\" {
            return true
        }
        if OrbitPathLogic.areCanonicalPathsEqual(normReq, normResp) {
            return true
        }
        let canonReq = OrbitPathLogic.normalizePath(normReq)
        let canonResp = OrbitPathLogic.normalizePath(normResp)
        if (isWindowsDrivePath(normReq) || isUncPath(normReq) || isWindowsDrivePath(normResp) || isUncPath(normResp)),
           !canonReq.isEmpty,
           canonReq.lowercased() == canonResp.lowercased() {
            return true
        }
        if canonReq.hasPrefix("~/") {
            let suffix = String(canonReq.dropFirst(1))
            if canonResp.lowercased().hasSuffix(suffix.lowercased()) {
                return true
            }
        }
        if canonReq.hasPrefix("/") {
            let standardizedReq = (canonReq as NSString).standardizingPath
            if standardizedReq == canonResp || OrbitPathLogic.areCanonicalPathsEqual(standardizedReq, canonResp) {
                return true
            }
        }
        // `orbit-daemon` canonicalizes existing directories (resolving symlinks such as
        // `/tmp` -> `/private/tmp` or symlinked workspaces) and only falls back to the
        // remote home directory when the requested directory does not exist.
        let respCompact = OrbitFormatters.compactPath(canonResp)
        let respLooksLikeHome = respCompact == "~" || canonResp == "/root"
        return !respLooksLikeHome
    }

    private func browseDirectoryScoped(_ path: String?, manualPath: String? = nil) {
        browseTask?.cancel()
        browseTask = nil
        listingGeneration &+= 1
        let generation = listingGeneration
        manualPathError = nil
        isSubmittingManualPath = manualPath != nil
        guard let scope = store.captureHostScope(hostId: targetHostId) else {
            manualPathError = OrbitL10n.tr("No host connected")
            isSubmittingManualPath = false
            return
        }

        browseTask = Task { @MainActor in
            await executeDirectoryFetch(
                path: path,
                manualPath: manualPath,
                scope: scope,
                generation: generation
            )
        }
    }

    @MainActor
    private func refreshDirectoryAsync(path: String?) async {
        browseTask?.cancel()
        browseTask = nil
        listingGeneration &+= 1
        let generation = listingGeneration
        manualPathError = nil
        isSubmittingManualPath = false
        guard let scope = store.captureHostScope(hostId: targetHostId) else {
            manualPathError = OrbitL10n.tr("No host connected")
            return
        }
        await executeDirectoryFetch(
            path: path,
            manualPath: nil,
            scope: scope,
            generation: generation
        )
    }

    @MainActor
    private func executeDirectoryFetch(
        path: String?,
        manualPath: String?,
        scope: OrbitHostRequestScope,
        generation: UInt64
    ) async {
        let outcome = await store.listRemoteDirectoryConfirmed(path, hostId: scope.hostId)
        guard generation == listingGeneration else { return }
        isSubmittingManualPath = false
        guard !Task.isCancelled, store.isScopeCurrent(scope), targetHostId == scope.hostId else { return }

        switch outcome {
        case let .success(snapshot):
            confirmedListing = snapshot
            if let manualPath, !Self.isRequestedPathSatisfied(requested: manualPath, resolved: snapshot.currentPath) {
                manualPathError = OrbitL10n.fmt("Directory not found: %@", manualPath)
                isEditingPath = true
            } else if manualPath != nil || !isEditingPath {
                finishManualPath(snapshot.currentPath)
            }
        case let .failure(error):
            manualPathError = error
            if manualPath != nil {
                isEditingPath = true
            } else if !isEditingPath {
                manualPathInput = path ?? "~"
            }
        case .stale:
            return
        }
    }

    // MARK: - Top Inline Breadcrumb Trail / Manual Path Controls (H-40)

    private func topNavigationControls(crumbs: [BreadcrumbSegment], currentPath: String) -> some View {
        let lastCrumbIndex = crumbs.count - 1
        let lastCrumbId = crumbs.last?.id

        return Group {
            if isEditingPath {
                HStack(spacing: OrbitSpacing.xs) {
                    Image(systemName: "folder")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)

                    TextField(OrbitL10n.tr("/path/to/workspace"), text: $manualPathInput)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($isPathFieldFocused)
                        .onSubmit {
                            submitManualPath()
                        }
                        .padding(.vertical, 10)

                    Button {
                        submitManualPath()
                    } label: {
                        Text(isSubmittingManualPath ? OrbitL10n.tr("Waiting…") : OrbitL10n.tr("Go"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(height: 30)
                            .background(palette.primary, in: Capsule())
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmittingManualPath)

                    Button {
                        OrbitHaptics.trigger(.selection)
                        if isSubmittingManualPath {
                            browseTask?.cancel()
                            browseTask = nil
                            listingGeneration &+= 1
                            isSubmittingManualPath = false
                        }
                        manualPathError = nil
                        isEditingPath = false
                        isPathFieldFocused = false
                        manualPathInput = currentPath
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 30, height: 30)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Cancel path editing"))
                }
                .padding(.leading, OrbitSpacing.md)
                .padding(.trailing, OrbitSpacing.xs)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .orbitGroupedInsetCard(cornerRadius: 12)
            } else {
                // Minimalist inline breadcrumb trail (NO left back button, NO segmented capsule pills,
                // single `/` separators, tappable ancestors, plain non-tappable current directory text).
                HStack(spacing: OrbitSpacing.xs) {
                    ZStack(alignment: .trailing) {
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 2) {
                                    ForEach(Array(crumbs.enumerated()), id: \.element.id) { idx, seg in
                                        let isLast = idx == lastCrumbIndex
                                        if idx > 0 && crumbs[idx - 1].label != "/" {
                                            Text("/")
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted.opacity(0.55))
                                                .accessibilityHidden(true)
                                        }

                                        if seg.isEllipsis {
                                            Text(seg.label)
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .padding(.horizontal, 2)
                                                .id(seg.id)
                                                .accessibilityHidden(true)
                                        } else if isLast {
                                            Text(seg.label)
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                                .padding(.horizontal, 4)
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
                                                    .padding(.horizontal, 6)
                                                    .frame(minHeight: OrbitSpacing.hitTarget)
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
                                if let lastCrumbId {
                                    proxy.scrollTo(lastCrumbId, anchor: .trailing)
                                }
                            }
                            .onChange(of: currentPath) { newPath in
                                if let updatedLastId = computeBreadcrumbSegments(for: newPath).last?.id {
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                                        proxy.scrollTo(updatedLastId, anchor: .trailing)
                                    }
                                }
                            }
                        }

                        LinearGradient(
                            colors: [palette.groupedCanvas.opacity(0), palette.groupedCanvas],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 18, height: OrbitSpacing.hitTarget)
                        .allowsHitTesting(false)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        OrbitHaptics.trigger(.selection)
                        manualPathInput = currentPath
                        isEditingPath = true
                        focusPathTask?.cancel()
                        focusPathTask = Task { @MainActor in
                            do { try await Task.sleep(nanoseconds: 60_000_000) } catch { return }
                            guard !Task.isCancelled else { return }
                            isPathFieldFocused = true
                        }
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Enter path manually"))
                }
                .frame(minHeight: OrbitSpacing.hitTarget)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.xs)
        .background(palette.groupedCanvas)
    }

    private func submitManualPath() {
        guard !isSubmittingManualPath else { return }
        let trimmed = manualPathInput.trimmingCharacters(in: .whitespacesAndNewlines)
        OrbitHaptics.trigger(.selection)
        filterQuery = ""
        isPathFieldFocused = false
        let pathToFetch = trimmed.isEmpty || trimmed == "~" ? nil : trimmed
        browseDirectoryScoped(pathToFetch, manualPath: trimmed)
    }

    // MARK: - Grouped Folders Section

    private func foldersSection(
        listing: FfiDirectoryListing?,
        entries: [FfiDirectoryEntry],
        hiddenCount: Int,
        filter: String
    ) -> some View {
        let lastIndex = entries.count - 1
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("Folders"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: OrbitSpacing.xs)
                if hiddenCount > 0 {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        showHiddenDirectories.toggle()
                    } label: {
                        Text(showHiddenDirectories ? OrbitL10n.tr("Hide .") : OrbitL10n.fmt("+.%d", hiddenCount))
                            .font(OrbitTypography.meta(.medium))
                            .monospacedDigit()
                            .foregroundStyle(showHiddenDirectories ? palette.primary : palette.fgSecondary)
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(
                                showHiddenDirectories ? palette.activeRowFill : palette.elevated,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        showHiddenDirectories
                            ? OrbitL10n.tr("Hide hidden directories")
                            : OrbitL10n.tr("Show hidden directories")
                    )
                    .accessibilityAddTraits(showHiddenDirectories ? .isSelected : [])
                }
            }
            .padding(.horizontal, OrbitSpacing.xs)

            LazyVStack(spacing: 0) {
                if listing == nil && manualPathError == nil {
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                        Text(OrbitL10n.tr("Loading directory…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.md)
                    .frame(minHeight: 48)
                } else if entries.isEmpty {
                    HStack {
                        Text(
                            filter.isEmpty
                                ? OrbitL10n.tr("No subfolders in this directory")
                                : OrbitL10n.tr("No matching folders")
                        )
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                        Spacer()
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.md)
                    .frame(minHeight: 48)
                } else {
                    ForEach(Array(entries.enumerated()), id: \.element.path) { idx, entry in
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
                                    .accessibilityHidden(true)

                                Text(entry.name)
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if entry.isGitRepo {
                                    Text(OrbitL10n.tr("git"))
                                        .font(OrbitTypography.meta(.medium))
                                        .foregroundStyle(palette.fgSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(palette.subtleFill, in: Capsule())
                                }

                                Spacer(minLength: OrbitSpacing.xs)

                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if idx < lastIndex {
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

    private func repositoriesSection(
        repos: [FfiDiscoveredProject],
        currentPath: String
    ) -> some View {
        let lastIndex = repos.count - 1
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.tr("Repositories"))
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, OrbitSpacing.xs)
                .accessibilityAddTraits(.isHeader)

            LazyVStack(spacing: 0) {
                ForEach(Array(repos.enumerated()), id: \.element.path) { idx, repo in
                    let isCurrent = OrbitPathLogic.areCanonicalPathsEqual(repo.path, currentPath)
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
                                .accessibilityHidden(true)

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
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 110, alignment: .trailing)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])

                    if idx < lastIndex {
                        OrbitHairline()
                            .padding(.leading, 44)
                    }
                }
            }
            .orbitGroupedInsetCard(cornerRadius: 14)
        }
    }

    // MARK: - Sticky Bottom Thumb-Zone Action Dock

    private func bottomActionDock(
        currentPath: String,
        folderName: String,
        pinnedProj: FfiClientProject?
    ) -> some View {
        let isPinned = pinnedProj != nil

        return VStack(spacing: 0) {
            OrbitHairline()

            VStack(spacing: OrbitSpacing.sm) {
                HStack(spacing: OrbitSpacing.xs) {
                    Image(systemName: "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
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
                                name: folderName,
                                directories: [currentPath],
                                hostId: targetHostId
                            )
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isPinned ? "pin.fill" : "pin")
                                .font(.system(size: 13, weight: .medium))
                                .accessibilityHidden(true)
                            Text(isPinned ? OrbitL10n.tr("Pinned") : OrbitL10n.tr("Pin"))
                                .font(OrbitTypography.subhead(.medium))
                        }
                        .foregroundStyle(isPinned ? palette.primary : palette.fgPrimary)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .background(isPinned ? palette.activeRowFill : palette.elevated, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isPinned ? .isSelected : [])

                    Button {
                        OrbitHaptics.trigger(.action)
                        if pinnedProj == nil && currentPath != "~" {
                            store.addProjectDirectory(hostId: targetHostId, name: folderName, path: currentPath)
                        }
                        store.startNewSessionDraft(cwd: currentPath, hostId: targetHostId)
                        dismiss()
                    } label: {
                        Text(OrbitL10n.fmt("Open %@", folderName))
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
            .padding(.vertical, OrbitSpacing.sm)
        }
        .background(palette.drawer)
    }
}
