import SwiftUI

// MARK: - File Explorer Tree & Inventory Caches (H-40)

extension WorkspaceFilesPanel {
    func computeSearchMatches(for key: SearchCacheKey) -> [String] {
        guard !key.trimmedLowerQuery.isEmpty else { return [] }
        let includeHidden = key.showHiddenFiles || key.trimmedLowerQuery.hasPrefix(".")
        let q = key.trimmedLowerQuery
        return workspacePaths.filter { path in
            if !includeHidden && Self.isHiddenOrNoisePath(path) {
                return false
            }
            return path.lowercased().contains(q)
        }
    }

    var resolvedSearchMatches: [String] {
        let key = currentSearchCacheKey
        if cachedSearchKey == key {
            return cachedSearchMatches
        }
        return computeSearchMatches(for: key)
    }

    func syncSearchCacheIfNeeded() {
        let key = currentSearchCacheKey
        guard cachedSearchKey != key else { return }
        cachedSearchMatches = computeSearchMatches(for: key)
        cachedSearchKey = key
    }

    func inventoryDidChange(_ paths: [String]) {
        inventoryRevision &+= 1
        directoryCache.removeAll()
        hiddenFileCount = paths.reduce(into: 0) { count, path in
            if Self.isHiddenOrNoisePath(path) { count += 1 }
        }
        cacheDirectoryEntries(paths, key: directoryCacheKey)
    }

    func cacheDirectoryEntries(_ paths: [String], key: DirectoryCacheKey) {
        guard directoryCache[key] == nil else { return }
        // Bound the number of cached directories for very large inventories.
        if directoryCache.count >= 16 { directoryCache.removeAll() }
        directoryCache[key] = buildDirectoryEntries(paths, key: key)
    }

    func buildDirectoryEntries(_ paths: [String], key: DirectoryCacheKey) -> [ExplorerEntry] {
        let prefix = key.directory.isEmpty ? "" : "\(key.directory)/"
        var dirCounts: [String: Int] = [:]
        var directFiles: [ExplorerEntry] = []

        for raw in paths {
            if !key.showHiddenFiles && Self.isHiddenOrNoisePath(raw) {
                continue
            }
            if !prefix.isEmpty && !raw.hasPrefix(prefix) {
                continue
            }
            let rest = prefix.isEmpty ? raw : String(raw.dropFirst(prefix.count))
            guard !rest.isEmpty else { continue }
            if let slashIdx = rest.firstIndex(of: "/") {
                let dirName = String(rest[..<slashIdx])
                guard !dirName.isEmpty else { continue }
                dirCounts[dirName, default: 0] += 1
            } else {
                directFiles.append(
                    ExplorerEntry(
                        id: "file:\(raw)",
                        name: rest,
                        fullPath: raw,
                        isDir: false,
                        childFileCount: 0
                    )
                )
            }
        }

        let dirs = dirCounts.map { dirName, count -> ExplorerEntry in
            let fullDir = prefix.isEmpty ? dirName : "\(prefix)\(dirName)"
            return ExplorerEntry(
                id: "dir:\(fullDir)",
                name: dirName,
                fullPath: fullDir,
                isDir: true,
                childFileCount: count
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let sortedFiles = directFiles.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return dirs + sortedFiles
    }

    var fileExplorerView: some View {
        let showBreadcrumbs = !isSearching && (!currentDir.isEmpty || !workspacePaths.isEmpty)
        let visibleCount = max(0, workspacePaths.count - (showHiddenFiles ? 0 : hiddenFileCount))
        let countLabel = OrbitL10n.fmt("%d files", visibleCount)
        let subtitleTail = showBreadcrumbs ? countLabel : "\(rootFolderName) · \(countLabel)"
        let dirty = resolvedDirtyPaths

        return VStack(spacing: 0) {
            // Single minimalist header
            HStack(spacing: OrbitSpacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Files"))
                        .font(OrbitTypography.title)
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        if let hostLabel = compactTargetHostLabel {
                            if let state = targetHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }
                            Text("\(hostLabel) · \(subtitleTail)")
                                .font(OrbitTypography.meta(.regular))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text(subtitleTail)
                                .font(OrbitTypography.meta(.regular))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Spacer(minLength: OrbitSpacing.xs)

                if let onClose {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        onClose()
                    } label: {
                        Text(OrbitL10n.tr("Done"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: true,
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.hairline,
                                fallbackShadowOpacity: palette.isDark ? 0.16 : 0.05
                            )
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Close"))
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, onClose != nil ? OrbitSpacing.md : OrbitSpacing.sm)
            .padding(.bottom, OrbitSpacing.xs)

            // Search bar + optional Show Hidden toggle (36pt visual capsule inside unclipped 44pt hit height)
            HStack(spacing: OrbitSpacing.xs) {
                HStack(spacing: 0) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.leading, 10)
                        .padding(.trailing, 6)
                        .accessibilityHidden(true)

                    TextField(OrbitL10n.tr("Filter files…"), text: $searchQuery)
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.trailing, searchQuery.isEmpty ? 10 : 0)

                    if !searchQuery.isEmpty {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(palette.fgMuted)
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Clear filter"))
                    }
                }
                .frame(minHeight: OrbitSpacing.hitTarget)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.recessed)
                        .padding(.vertical, 4)
                }

                if hiddenFileCount > 0 {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        showHiddenFiles.toggle()
                    } label: {
                        Text(
                            showHiddenFiles
                                ? OrbitL10n.tr("Hide hidden")
                                : OrbitL10n.fmt("+%d hidden", hiddenFileCount)
                        )
                        .font(OrbitTypography.meta(.medium))
                        .monospacedDigit()
                        .foregroundStyle(showHiddenFiles ? palette.primary : palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .background(
                            showHiddenFiles ? palette.activeRowFill : palette.subtleFill,
                            in: Capsule()
                        )
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityAddTraits(showHiddenFiles ? .isSelected : [])
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)

            // Minimalist inline `~ / Code / orbit` breadcrumb trail (parity with DirectoryBrowserSheet, H-40)
            if showBreadcrumbs {
                OrbitWorkspaceBreadcrumbTrail(
                    segments: breadcrumbSegments,
                    onSelectDir: { targetDir in
                        OrbitHaptics.trigger(.selection)
                        currentDir = targetDir
                    }
                )
            }

            OrbitHairline()

            if isSearching {
                explorerSearchResultsList(matches: resolvedSearchMatches, dirty: dirty)
            } else {
                explorerDirectoryList(dirty: dirty)
            }
        }
    }

    private func explorerSearchResultsList(matches: [String], dirty: Set<String>) -> some View {
        Group {
            if matches.isEmpty {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                    Text(OrbitL10n.tr("No matching files"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text(OrbitL10n.fmt("%d matches", matches.count))
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, OrbitSpacing.xs)

                        ForEach(matches, id: \.self) { path in
                            let base = OrbitPathLogic.basename(path)
                            let isDirty = dirty.contains(path)
                            Button {
                                openFileFromExplorer(path: path)
                            } label: {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Image(systemName: OrbitFormatters.semanticFileIcon(for: base))
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                        .frame(width: 20)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(base)
                                            .font(OrbitTypography.subhead(.medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if path.contains("/") {
                                            Text(Self.parentDirectoryPath(path))
                                                .font(OrbitTypography.code(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }

                                    Spacer(minLength: OrbitSpacing.xs)

                                    if isDirty {
                                        Circle()
                                            .fill(palette.warning)
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 8)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(
                                isDirty ? "\(path), \(OrbitL10n.tr("Modified"))" : path
                            )

                            OrbitHairline()
                                .padding(.leading, 44)
                        }
                    }
                    .padding(.vertical, OrbitSpacing.xs)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
    }

    private func explorerDirectoryList(dirty: Set<String>) -> some View {
        Group {
            if directoryEntries.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: OrbitSpacing.sm) {
                        Spacer(minLength: 80)
                        Image(systemName: "folder")
                            .font(.system(size: 26))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(
                            workspacePaths.isEmpty
                                ? OrbitL10n.tr("Loading workspace files…")
                                : OrbitL10n.tr("No files in this directory")
                        )
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity)
                }
                .refreshable {
                    await pullRefreshExplorer()
                }
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(directoryEntries) { entry in
                            let isDirty = !entry.isDir && dirty.contains(entry.fullPath)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                if entry.isDir {
                                    currentDir = entry.fullPath
                                } else {
                                    openFileFromExplorer(path: entry.fullPath)
                                }
                            } label: {
                                HStack(spacing: OrbitSpacing.sm + 2) {
                                    Image(
                                        systemName: entry.isDir
                                            ? "folder"
                                            : OrbitFormatters.semanticFileIcon(for: entry.name)
                                    )
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(entry.isDir ? palette.primary : palette.fgSecondary)
                                    .frame(width: 20, alignment: .center)
                                    .accessibilityHidden(true)

                                    Text(entry.name)
                                        .font(entry.isDir ? OrbitTypography.subhead(.medium) : OrbitTypography.subhead(.regular))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    if isDirty {
                                        Circle()
                                            .fill(palette.warning)
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                    }

                                    Spacer(minLength: OrbitSpacing.xs)

                                    if entry.isDir {
                                        Text("\(entry.childFileCount)")
                                            .font(OrbitTypography.code(.regular).monospacedDigit())
                                            .foregroundStyle(palette.fgMuted)
                                            .layoutPriority(1)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.fgMuted)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 8)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(
                                entry.isDir
                                    ? "\(entry.name), \(OrbitL10n.tr("Directory")), \(OrbitL10n.fmt("%d files", entry.childFileCount))"
                                    : (isDirty ? "\(entry.name), \(OrbitL10n.tr("Modified"))" : entry.name)
                            )
                            .contextMenu {
                                if isDirty, let onOpenDiff {
                                    Button {
                                        onOpenDiff(entry.fullPath, effectiveHostId, effectiveCwd)
                                    } label: {
                                        Label(OrbitL10n.tr("Open Diff"), systemImage: "arrow.left.arrow.right")
                                    }
                                }
                            }

                            OrbitHairline()
                                .padding(.leading, 46)
                        }
                    }
                    .padding(.vertical, OrbitSpacing.xs)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await pullRefreshExplorer()
                }
            }
        }
    }
}
