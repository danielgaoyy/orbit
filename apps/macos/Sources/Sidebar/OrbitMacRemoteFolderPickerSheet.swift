import AppKit
import SwiftUI

/// Native macOS sheet for browsing and adding a project folder on a remote Orbit host.
/// Supports Discovered Git Repo quick-picks, Home (`~`) + Up navigation, clickable cross-platform
/// breadcrumbs (POSIX/Windows/UNC), manual path entry with Go, single-click select + double-click
/// drill-down, live folder filtering, and real error feedback (zero silent `nil` swallows).
struct OrbitMacRemoteFolderPickerSheet: View {
    @Bindable var store: OrbitMacAppStore
    let host: FfiHostCard
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var listing: FfiDirectoryListing?
    @State private var isLoading: Bool = true
    @State private var isAdding: Bool = false
    @State private var manualPath: String = ""
    @State private var folderFilter: String = ""
    @State private var selectedEntryPath: String?
    @State private var errorMessage: String?
    @State private var alertErrorMessage: String?
    @State private var loadGeneration: UInt64 = 0

    private var currentHostConnectionState: FfiConnectionState {
        store.fleet.hosts.first(where: { $0.hostId == host.hostId })?.connectionState ?? host.connectionState
    }

    private var currentPath: String {
        OrbitDirectoryPathLogic.resolveCurrentPath(
            listingPath: listing?.currentPath,
            fallbackCwd: manualPath
        )
    }

    private var breadcrumbSegments: [DirectoryBreadcrumbSegment] {
        OrbitDirectoryPathLogic.computeBreadcrumbSegments(for: currentPath)
    }

    /// Up to 6 recently modified unpinned Git repositories discovered on this host (excluding bare `~`).
    private var discoveredGitRepos: [FfiDiscoveredProject] {
        guard let detail = store.fleet.hostDetailsById[host.hostId] else { return [] }
        let existingDirs: Set<String> = Set(
            (store.fleet.sidebar?.projects ?? [])
                .filter { $0.hostId == host.hostId }
                .flatMap { $0.directories + [$0.primaryCwd] }
                .map { OrbitProjectMatcher.normalizeProjectPath($0) }
        )
        var seen = Set<String>()
        return detail.discoveredProjects
            .filter { repo in
                guard repo.isGitRepo else { return false }
                let norm = OrbitProjectMatcher.normalizeProjectPath(repo.path)
                guard OrbitProjectMatcher.formatTildeProjectPath(norm) != "~" else { return false }
                guard !existingDirs.contains(norm) else { return false }
                return seen.insert(norm).inserted
            }
            .sorted { $0.lastModifiedUnix > $1.lastModifiedUnix }
            .prefix(6)
            .map { $0 }
    }

    private var filteredEntries: [FfiDirectoryEntry] {
        let entries = listing?.entries ?? []
        let trimmed = folderFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter { entry in
            OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: entry.name) != nil
        }
    }

    private var effectiveSelectionPath: String {
        if let selectedEntryPath, !selectedEntryPath.isEmpty {
            return selectedEntryPath
        }
        return listing?.currentPath ?? manualPath
    }

    private var addButtonLabel: String {
        let chosen = effectiveSelectionPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chosen.isEmpty else { return OrbitL10n.tr("Add Project") }
        let folderName = OrbitDirectoryPathLogic.resolveFolderName(for: chosen)
        if folderName.isEmpty || folderName == "~" || folderName == "/" {
            return OrbitL10n.tr("Add Project")
        }
        return "\(OrbitL10n.tr("Add")) \(folderName)"
    }

    var body: some View {
        VStack(spacing: 0) {
            // 1. Header
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)

                VStack(alignment: .leading, spacing: 1) {
                    Text("\(OrbitL10n.tr("Add Project")) · \(host.displayName)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if let ssh = host.sshAlias, !ssh.isEmpty {
                        Text(ssh)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Close"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            OrbitMacHairline()

            // 2. Discovered Git Repos quick-pick section
            let repos = discoveredGitRepos
            if !repos.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.tr("Discovered Git Repos"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        Text(OrbitL10n.tr("One-click add"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgFaint)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(repos, id: \.path) { repo in
                                Button {
                                    addProjectAndDismiss(path: repo.path)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "folder.fill")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(palette.fgSecondary)
                                        Text(repo.name)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        if let branch = repo.gitBranch, !branch.isEmpty {
                                            Text(branch)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(palette.fgFaint)
                                                .lineLimit(1)
                                        }
                                        Image(systemName: "plus")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(palette.accentSky)
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 25)
                                    .background(
                                        palette.subtleFill,
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isAdding)
                                .help(OrbitProjectMatcher.formatTildeProjectPath(repo.path))
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                OrbitMacHairline()
            }

            // 3. Toolbar: Home (~) + Up + Manual Path Entry + Go
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Button {
                        Task { @MainActor in await loadPath(nil) }
                    } label: {
                        Image(systemName: "house")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(width: 26, height: 26)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading)
                    .help(OrbitL10n.tr("Home (~)"))

                    Button {
                        if let parent = listing?.parentPath {
                            Task { @MainActor in await loadPath(parent) }
                        }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(listing?.parentPath != nil ? palette.fgPrimary : palette.fgFaint)
                            .frame(width: 26, height: 26)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(listing?.parentPath == nil || isLoading)
                    .help(OrbitL10n.tr("Parent Folder"))

                    TextField("~", text: $manualPath)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .onSubmit {
                            let target = manualPath.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task { @MainActor in await loadPath(target.isEmpty ? nil : target) }
                        }

                    OrbitMacPillButton(title: OrbitL10n.tr("Go")) {
                        let target = manualPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { @MainActor in await loadPath(target.isEmpty ? nil : target) }
                    }
                    .disabled(isLoading)
                }

                // 4. Clickable Breadcrumb Path Bar
                breadcrumbBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            // 5. Inline Error Banner (preserves current listing if a navigation step fails)
            if let errorMessage, listing != nil {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.danger)
                    Text(errorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button(OrbitL10n.tr("Home (~)")) {
                        Task { @MainActor in await loadPath(nil) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)

                    Button {
                        self.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(palette.danger.opacity(0.11))
            }

            OrbitMacHairline()

            // Optional directory filter when current folder has many subfolders
            if (listing?.entries.count ?? 0) >= 8 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)
                    TextField(OrbitL10n.tr("Filter subfolders…"), text: $folderFilter)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgPrimary)
                    if !folderFilter.isEmpty {
                        Button {
                            folderFilter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.subtleFill.opacity(0.6))

                OrbitMacHairline()
            }

            // 6. Directory Entries List (Single-click select, double-click drill-down, hover Open/Add)
            Group {
                if isLoading && listing == nil {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(OrbitL10n.tr("Loading folders…"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, listing == nil {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(palette.danger)
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgPrimary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        HStack(spacing: 8) {
                            OrbitMacPillButton(title: OrbitL10n.tr("Retry"), systemImage: "arrow.clockwise") {
                                let target = manualPath.trimmingCharacters(in: .whitespacesAndNewlines)
                                Task { @MainActor in await loadPath(target.isEmpty ? nil : target) }
                            }
                            if currentHostConnectionState == .disconnected {
                                OrbitMacPillButton(title: OrbitL10n.tr("Reconnect"), isProminent: true) {
                                    Task { @MainActor in await reconnectAndReload() }
                                }
                                .disabled(isLoading)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !filteredEntries.isEmpty {
                    let rowSizing = OrbitMacNativeSidebarMetrics.shared.sizing
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: rowSizing.rowSpacing) {
                            ForEach(filteredEntries, id: \.path) { entry in
                                OrbitMacRemoteFolderEntryRow(
                                    entry: entry,
                                    isSelected: selectedEntryPath == entry.path,
                                    sizing: rowSizing,
                                    onSelect: {
                                        selectedEntryPath = (selectedEntryPath == entry.path) ? nil : entry.path
                                    },
                                    onDrillDown: {
                                        Task { @MainActor in await loadPath(entry.path) }
                                    },
                                    onQuickAdd: {
                                        addProjectAndDismiss(path: entry.path)
                                    }
                                )
                            }
                        }
                        .padding(8)
                    }
                } else if !folderFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 8) {
                        Text(OrbitL10n.tr("No matching subfolders"))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                        Button(OrbitL10n.tr("Clear Filter")) {
                            folderFilter = ""
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.accentSky)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(OrbitL10n.tr("No subfolders"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 240, maxHeight: 330)

            OrbitMacHairline()

            // 7. Footer
            HStack(spacing: 8) {
                if isLoading && listing != nil {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(OrbitProjectMatcher.formatTildeProjectPath(effectiveSelectionPath))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                OrbitMacPillButton(
                    title: addButtonLabel,
                    isProminent: true
                ) {
                    let chosen = effectiveSelectionPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !chosen.isEmpty else { return }
                    addProjectAndDismiss(path: chosen)
                }
                .disabled(isAdding || effectiveSelectionPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 520)
        .background(palette.elevated)
        .alert(
            OrbitL10n.tr("Remote Folder Error"),
            isPresented: Binding(
                get: { alertErrorMessage != nil },
                set: { open in if !open { alertErrorMessage = nil } }
            )
        ) {
            Button(OrbitL10n.tr("OK"), role: .cancel) {
                alertErrorMessage = nil
            }
        } message: {
            Text(alertErrorMessage ?? "")
        }
        .task(id: host.hostId) {
            async let initialDir: Void = loadPath(nil)
            if store.fleet.hostDetailsById[host.hostId] == nil, let core = store.session?.core {
                await store.fleet.refreshHostDetail(hostId: host.hostId, core: core)
            }
            await initialDir
        }
    }

    @ViewBuilder
    private var breadcrumbBar: some View {
        let segments = breadcrumbSegments
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { idx, segment in
                        let isLast = idx == segments.count - 1
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                        }
                        if segment.isEllipsis {
                            Text(segment.label)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 3)
                                .id(segment.id)
                        } else {
                            Button {
                                guard !isLast, !segment.targetPath.isEmpty else { return }
                                Task { @MainActor in await loadPath(segment.targetPath) }
                            } label: {
                                Text(segment.label)
                                    .font(.system(size: 11, weight: isLast ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(isLast ? palette.fgPrimary : palette.fgMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(
                                        isLast ? palette.subtleFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(isLast || isLoading)
                            .id(segment.id)
                        }
                    }
                }
                .padding(.vertical, 1)
            }
            .onChange(of: currentPath) { _, _ in
                if let lastId = segments.last?.id {
                    proxy.scrollTo(lastId, anchor: .trailing)
                }
            }
        }
    }

    @MainActor
    private func addProjectAndDismiss(path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAdding else { return }
        isAdding = true
        Task { @MainActor in
            defer { isAdding = false }
            guard let core = store.session?.core else {
                alertErrorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
                return
            }
            let name = OrbitPathLogic.basename(trimmed)
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.upsertProject(
                        projectId: nil,
                        hostId: host.hostId,
                        name: name.isEmpty ? trimmed : name,
                        directories: [trimmed]
                    )
                }
                guard store.session != nil else { return }
                let projectKey = "\(host.hostId)::\(trimmed)"
                let normKey = "\(host.hostId)::\(OrbitProjectMatcher.normalizeProjectPath(trimmed))"
                var unhidePatch: [String: Bool] = [:]
                for candidate in [projectKey, normKey] {
                    if store.sidebarPrefs.hiddenProjectKeys.remove(candidate) != nil {
                        unhidePatch[candidate] = false
                    }
                }
                if !unhidePatch.isEmpty {
                    store.enqueueUiPreferencesWrite(
                        patch: FfiClientUiPreferencesPatch(hiddenProjectKeys: unhidePatch),
                        refreshSidebarAfter: false
                    )
                }
                await store.fleet.refreshSidebar(core: core)
                store.showToast("\(OrbitL10n.tr("Add Project")): \(name.isEmpty ? trimmed : name)", style: .success)
                onDismiss()
            } catch {
                alertErrorMessage = error.localizedDescription
            }
        }
    }

    @MainActor
    private func reconnectAndReload() async {
        guard let core = store.session?.core else {
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        loadGeneration &+= 1
        let gen = loadGeneration
        isLoading = true
        errorMessage = nil
        let targetHostId = host.hostId

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.connectHost(hostId: targetHostId)
        }
        guard !Task.isCancelled, loadGeneration == gen, store.session != nil else { return }

        let deadline = Date().addingTimeInterval(5.0)
        var isOnline = false
        while Date() < deadline {
            guard !Task.isCancelled, loadGeneration == gen, store.session != nil else { return }
            await store.fleet.refreshOverview(core: core)
            let state = store.fleet.hosts.first(where: { $0.hostId == targetHostId })?.connectionState
            if state == .onlineDirect || state == .onlineRelay {
                isOnline = true
                break
            }
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
        }
        guard !Task.isCancelled, loadGeneration == gen, store.session != nil else { return }
        await store.fleet.refreshSidebar(core: core)
        if isOnline {
            await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
        }
        guard !Task.isCancelled, loadGeneration == gen, store.session != nil else { return }
        await loadPath(nil)
    }

    @MainActor
    private func loadPath(_ path: String?) async {
        loadGeneration &+= 1
        let gen = loadGeneration
        isLoading = true
        errorMessage = nil
        selectedEntryPath = nil
        folderFilter = ""

        guard let core = store.session?.core else {
            guard loadGeneration == gen else { return }
            isLoading = false
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        let targetHostId = host.hostId
        do {
            let result: FfiDirectoryListing = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.listDirectoryConfirmed(hostId: targetHostId, path: path)
            }
            guard !Task.isCancelled, loadGeneration == gen else { return }
            listing = result
            manualPath = result.currentPath
            isLoading = false
        } catch {
            guard !Task.isCancelled, loadGeneration == gen else { return }
            isLoading = false
            let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            errorMessage = detail.isEmpty ? OrbitL10n.tr("Unable to browse remote directory") : detail
        }
    }
}

private struct OrbitMacRemoteFolderEntryRow: View {
    let entry: FfiDirectoryEntry
    let isSelected: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let onSelect: () -> Void
    let onDrillDown: () -> Void
    let onQuickAdd: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: entry.isGitRepo ? "folder.fill" : "folder")
                .font(.system(size: sizing.iconFontSize, weight: .medium))
                .foregroundStyle(entry.isGitRepo ? palette.fgPrimary : palette.fgMuted)
                .frame(width: 16, height: 16)

            Text(entry.name)
                .font(.system(size: sizing.titleFontSize, weight: isSelected ? .medium : .regular))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            Spacer(minLength: 6)

            if entry.isGitRepo {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9.5, weight: .medium))
                    Text("Git")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.subtleFill, in: Capsule())
            }

            if isHovered || isSelected {
                Button(OrbitL10n.tr("Add")) {
                    onQuickAdd()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.accentSky)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.accentSky.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .help("\(OrbitL10n.tr("Add")) \(entry.name)")
            }

            Button(action: onDrillDown) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgFaint)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Open folder"))
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: sizing.rowCornerRadius, style: .continuous)
                .fill(
                    isSelected
                        ? Color(nsColor: .systemFill)
                        : (isHovered ? Color(nsColor: .tertiarySystemFill) : Color.clear)
                )
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(count: 2) {
            onDrillDown()
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
        .help(OrbitProjectMatcher.formatTildeProjectPath(entry.path))
    }
}
