import SwiftUI

@MainActor
struct FleetDrawerView: View, Equatable {
    let store: OrbitIosStore
    let isCompactOverlay: Bool

    @ObservedObject var sidebarState: OrbitSidebarState
    @StateObject var chrome: FleetDrawerChrome

    struct ArchiveWorkspaceRequest: Equatable {
        let hostId: String
        let workspaceId: String
        let title: String
        let keepUnclassified: Bool
        var isEmptyDelete: Bool = false
    }

    struct MergeWorkspaceRequest: Equatable {
        let hostId: String
        let sourceWorkspaceId: String
        let sourceTitle: String
        let targetWorkspaceId: String
        let targetTitle: String
        let threadCount: Int
    }

    struct DeleteAgentRequest: Equatable {
        let hostId: String
        let agentId: String
        let title: String
        let provider: FfiProviderKind
    }

    @Environment(\.orbitPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @FocusState private var isSearchFocused: Bool
    @State var confirmArchiveWorkspace: ArchiveWorkspaceRequest? = nil
    @State var confirmMergeWorkspace: MergeWorkspaceRequest? = nil
    @State private var confirmDeleteAgent: DeleteAgentRequest? = nil
    @State private var confirmRemoveProject: FfiSidebarProjectGroup? = nil

    @State private var projectToRename: FfiSidebarProjectGroup?
    @State private var projectName = ""

    init(store: OrbitIosStore, isCompactOverlay: Bool) {
        self.store = store
        self.isCompactOverlay = isCompactOverlay
        _sidebarState = ObservedObject(wrappedValue: store.sidebarState)
        _chrome = StateObject(
            wrappedValue: FleetDrawerChrome(
                store: store,
                isCompactOverlay: isCompactOverlay
            )
        )
    }

    nonisolated static func == (lhs: FleetDrawerView, rhs: FleetDrawerView) -> Bool {
        lhs.store === rhs.store && lhs.isCompactOverlay == rhs.isCompactOverlay
    }

    private var trimmedSearchQuery: String {
        sidebarState.drawerSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isShowingSearchResults: Bool {
        sidebarState.rows.first.map {
            $0.section == .search || $0.section == .searchConversations || $0.section == .searchProjects
        } ?? false
    }

    private var isSearchActive: Bool {
        isSearchFocused || !sidebarState.drawerSearchQuery.isEmpty
    }

    var softSurfaceFill: Color {
        DrawerLayout.softSurfaceFill(for: palette)
    }

    var selectedRowFill: Color {
        DrawerLayout.selectedRowFill(for: palette)
    }

    func closeDrawerIfCompact() {
        guard isCompactOverlay else { return }
        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
            store.isDrawerOpen = false
        }
    }

    var body: some View {
        drawerContentList
            .background(drawerSurfaceBackground)
            .onAppear {
                chrome.setVisible(!isCompactOverlay || store.isDrawerOpen, store: store)
            }
            .onReceive(store.$isDrawerOpen.removeDuplicates()) { isOpen in
                chrome.setVisible(!isCompactOverlay || isOpen, store: store)
                if isCompactOverlay && !isOpen && isSearchFocused { isSearchFocused = false }
                if isOpen {
                    store.refreshPersonalAgentBriefingState()
                }
            }
            .confirmationDialog(
                confirmArchiveWorkspace?.isEmptyDelete == true
                    ? OrbitL10n.fmt("Delete \"%@\"?", confirmArchiveWorkspace?.title ?? "")
                    : confirmArchiveWorkspace?.keepUnclassified == true
                        ? OrbitL10n.fmt("Dissolve \"%@\"?", confirmArchiveWorkspace?.title ?? "")
                        : OrbitL10n.fmt("Archive \"%@\"?", confirmArchiveWorkspace?.title ?? ""),
                isPresented: Binding(
                    get: { confirmArchiveWorkspace != nil },
                    set: { if !$0 { confirmArchiveWorkspace = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let req = confirmArchiveWorkspace {
                    Button(
                        req.isEmptyDelete
                            ? OrbitL10n.tr("Delete Workspace")
                            : req.keepUnclassified
                                ? OrbitL10n.tr("Dissolve Workspace")
                                : OrbitL10n.tr("Archive Workspace & Sessions"),
                        role: .destructive
                    ) {
                        confirmArchiveWorkspace = nil
                        archiveProjectWorkspace(
                            hostId: req.hostId,
                            workspaceId: req.workspaceId,
                            keepUnclassified: req.keepUnclassified,
                            isEmptyDelete: req.isEmptyDelete
                        )
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    confirmArchiveWorkspace = nil
                }
            } message: {
                Text(
                    confirmArchiveWorkspace?.isEmptyDelete == true
                        ? OrbitL10n.tr("This empty workspace will be removed.")
                        : confirmArchiveWorkspace?.keepUnclassified == true
                            ? OrbitL10n.tr("Conversations will be kept in Unassigned.")
                            : OrbitL10n.tr("All conversations in this workspace will be archived.")
                )
            }
            .confirmationDialog(
                confirmMergeWorkspace.map {
                    OrbitL10n.fmt("Merge \"%@\" into \"%@\"?", $0.sourceTitle, $0.targetTitle)
                } ?? OrbitL10n.tr("Merge Workspaces?"),
                isPresented: Binding(
                    get: { confirmMergeWorkspace != nil },
                    set: { if !$0 { confirmMergeWorkspace = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let req = confirmMergeWorkspace {
                    Button(OrbitL10n.tr("Merge Workspaces"), role: .destructive) {
                        confirmMergeWorkspace = nil
                        store.mergeWorkspaces(
                            sourceWorkspaceId: req.sourceWorkspaceId,
                            targetWorkspaceId: req.targetWorkspaceId,
                            hostId: req.hostId
                        )
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    confirmMergeWorkspace = nil
                }
            } message: {
                if let req = confirmMergeWorkspace {
                    Text(
                        req.threadCount > 0
                            ? OrbitL10n.fmt("Moves %d sessions into \"%@\" and removes \"%@\".", req.threadCount, req.targetTitle, req.sourceTitle)
                            : OrbitL10n.fmt("Merges \"%@\" into \"%@\".", req.sourceTitle, req.targetTitle)
                    )
                }
            }
            .confirmationDialog(
                confirmDeleteAgent.map {
                    let label = $0.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    return OrbitL10n.fmt(
                        "Permanently delete \"%@\"?",
                        label.isEmpty ? OrbitFormatters.providerLabel($0.provider) : label
                    )
                } ?? OrbitL10n.tr("Permanently delete conversation?"),
                isPresented: Binding(
                    get: { confirmDeleteAgent != nil },
                    set: { if !$0 { confirmDeleteAgent = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let req = confirmDeleteAgent {
                    Button(OrbitL10n.tr("Delete Forever"), role: .destructive) {
                        OrbitHaptics.trigger(.warning)
                        confirmDeleteAgent = nil
                        store.deleteAgentPermanently(req.agentId, hostId: req.hostId)
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    confirmDeleteAgent = nil
                }
            } message: {
                Text(OrbitL10n.tr("This permanently removes the session history from the host daemon and cannot be undone."))
            }
            .alert(
                confirmRemoveProject?.pinnedProjectId != nil
                    ? OrbitL10n.tr("Remove Project?")
                    : OrbitL10n.tr("Hide Project?"),
                isPresented: Binding(
                    get: { confirmRemoveProject != nil },
                    set: { if !$0 { confirmRemoveProject = nil } }
                )
            ) {
                if let proj = confirmRemoveProject {
                    Button(
                        proj.pinnedProjectId != nil
                            ? OrbitL10n.tr("Remove Project")
                            : OrbitL10n.tr("Hide Project"),
                        role: .destructive
                    ) {
                        OrbitHaptics.trigger(.warning)
                        confirmRemoveProject = nil
                        if let pinnedId = proj.pinnedProjectId {
                            store.deleteProject(pinnedId, hostId: proj.hostId)
                        } else {
                            store.hideProject(hostId: proj.hostId, primaryCwd: proj.primaryCwd)
                        }
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    confirmRemoveProject = nil
                }
            } message: {
                if let proj = confirmRemoveProject {
                    let activeCount = proj.conversations.filter {
                        $0.agent.isSessionInFlight || $0.agent.isAwaitingPermission
                    }.count
                    if activeCount > 0 {
                        Text(OrbitL10n.fmt("Remove \"%@\" from Orbit? %d active sessions are still running. Files on disk are untouched.", proj.name, activeCount))
                    } else {
                        Text(OrbitL10n.fmt("Remove \"%@\" from Orbit? Files on disk are untouched.", proj.name))
                    }
                }
            }
            .alert(
                OrbitL10n.tr("Rename Project"),
                isPresented: Binding(
                    get: { projectToRename != nil },
                    set: { if !$0 { projectToRename = nil } }
                )
            ) {
                TextField(OrbitL10n.tr("Title"), text: $projectName)
                Button(OrbitL10n.tr("Save")) {
                    if let project = projectToRename {
                        store.renameSidebarProject(project, newName: projectName)
                    }
                    projectToRename = nil
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) { projectToRename = nil }
            }
    }

    // MARK: - Projects Section Header

    private func projectsSectionHeaderRow(hasPreProjectRows: Bool) -> some View {
        // C11: Light filter indicator dot ONLY when filter != .all (never on sort-only changes).
        let isFilterActive = chrome.state.filter != .all
        let allProjectsCollapsed = store.areAllProjectsCollapsed
        return HStack(spacing: -4) {
            Text(OrbitL10n.tr("Projects"))
                .font(DrawerTypography.sectionHeader())
                .foregroundStyle(palette.fgMuted)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: OrbitSpacing.xs)

            Menu {
                Section(OrbitL10n.tr("Sort by")) {
                    Picker(
                        selection: Binding(
                            get: { chrome.state.sort },
                            set: { option in
                                OrbitHaptics.trigger(.selection)
                                store.sidebarProjectSort = option
                            }
                        )
                    ) {
                        ForEach(OrbitSidebarProjectSort.allCases) { option in
                            Label(OrbitL10n.tr(option.label), systemImage: sortOptionIcon(option))
                                .tag(option)
                        }
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.inline)
                }

                Section(OrbitL10n.tr("Show")) {
                    Picker(
                        selection: Binding(
                            get: { chrome.state.filter },
                            set: { option in
                                OrbitHaptics.trigger(.selection)
                                store.sidebarThreadFilter = option
                            }
                        )
                    ) {
                        ForEach(OrbitSidebarThreadFilter.allCases) { option in
                            Label(OrbitL10n.tr(option.label), systemImage: filterOptionIcon(option))
                                .tag(option)
                        }
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.inline)
                }

                if !sidebarState.projectsById.isEmpty {
                    Section {
                        Button {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                store.collapseOrExpandAllProjects()
                            }
                        } label: {
                            Label(
                                allProjectsCollapsed ? OrbitL10n.tr("Expand All") : OrbitL10n.tr("Collapse All"),
                                systemImage: allProjectsCollapsed
                                    ? "rectangle.expand.vertical"
                                    : "rectangle.compress.vertical"
                            )
                        }
                    }
                }

                Section {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        closeDrawerIfCompact()
                        store.presentSheetSafely(.archivedThreads)
                    } label: {
                        let archivedCount = chrome.state.archivedCount
                        Label(
                            archivedCount > 0
                                ? OrbitL10n.fmt("Archived Conversations (%d)", archivedCount)
                                : OrbitL10n.tr("Archived Conversations"),
                            systemImage: "archivebox"
                        )
                    }
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isFilterActive ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 30, height: 30)
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .hoverEffect(.highlight)

                    if isFilterActive {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5.5, height: 5.5)
                            .overlay(Circle().stroke(palette.drawer, lineWidth: 1.5))
                            .offset(x: -4, y: 4)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: DrawerLayout.trailingActionButtonWidth, height: DrawerLayout.sectionHeaderMinHeight + 6)
                .contentShape(Rectangle())
            }
            .tint(palette.fgPrimary)
            .accessibilityLabel(OrbitL10n.tr("Sort and filter projects"))
            .accessibilityValue("\(OrbitL10n.tr(chrome.state.sort.label)), \(OrbitL10n.tr(chrome.state.filter.label))")
            .accessibilityAddTraits(isFilterActive ? .isSelected : [])

            if chrome.state.hostCount == 1, let onlyHostId = chrome.state.firstHostId {
                Button {
                    OrbitHaptics.trigger(.selection)
                    closeDrawerIfCompact()
                    store.openDirectoryBrowser(hostId: onlyHostId)
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 30, height: 30)
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .hoverEffect(.highlight)
                        .frame(width: DrawerLayout.trailingActionButtonWidth, height: DrawerLayout.sectionHeaderMinHeight + 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
                .accessibilityLabel(OrbitL10n.tr("Add Project"))
            } else if chrome.state.hostCount > 1 {
                Menu {
                    Section(OrbitL10n.tr("Add project from")) {
                        ForEach(chrome.state.hostEntries) { host in
                            Button {
                                OrbitHaptics.trigger(.selection)
                                closeDrawerIfCompact()
                                store.openDirectoryBrowser(hostId: host.hostId)
                            } label: {
                                Text(host.compactLabel)
                                if !host.statusDetail.isEmpty {
                                    Text(host.statusDetail)
                                }
                                Image(systemName: host.statusSymbolName)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 30, height: 30)
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .hoverEffect(.highlight)
                        .frame(width: DrawerLayout.trailingActionButtonWidth, height: DrawerLayout.sectionHeaderMinHeight + 6)
                        .contentShape(Rectangle())
                }
                .tint(palette.fgPrimary)
                .accessibilityLabel(OrbitL10n.tr("Add Project"))
            }
        }
        .padding(.leading, DrawerLayout.rowOuterInset + DrawerLayout.rowInnerLeading)
        .padding(.trailing, DrawerLayout.headerTrailingActionPadding)
        .frame(minHeight: DrawerLayout.sectionHeaderMinHeight)
        .listRowInsets(EdgeInsets(top: hasPreProjectRows ? 18 : 16, leading: 0, bottom: 0, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func sortOptionIcon(_ option: OrbitSidebarProjectSort) -> String {
        switch option {
        case .recent: return "clock"
        case .alphabetical: return "textformat.abc"
        case .manual: return "arrow.up.arrow.down"
        }
    }

    private func filterOptionIcon(_ option: OrbitSidebarThreadFilter) -> String {
        switch option {
        case .all: return "list.bullet"
        case .activeUnread: return "circle.inset.filled"
        }
    }

    private var drawerSurfaceBackground: some View {
        palette.drawer.ignoresSafeArea()
    }

    // MARK: - Top Bar: Floating Liquid Glass `[ 🔍 Search ]  [ ✎ ]` (0pt vertical alignment with Stage header)

    private var drawerTopBar: some View {
        let hasQuery = !sidebarState.drawerSearchQuery.isEmpty
        let searchActive = isSearchActive
        return OrbitGlassContainer(spacing: OrbitSpacing.sm) {
            HStack(spacing: searchActive ? OrbitSpacing.xs : OrbitSpacing.sm - 2) {
                HStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isSearchFocused ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 14, alignment: .center)
                        .accessibilityHidden(true)

                    TextField(
                        "",
                        text: Binding(
                            get: { sidebarState.drawerSearchQuery },
                            set: { store.drawerSearchQuery = $0 }
                        ),
                        prompt: Text(OrbitL10n.tr("Search")).foregroundStyle(palette.fgMuted.opacity(0.68))
                    )
                    .focused($isSearchFocused)
                    .font(DrawerTypography.rowTitle(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.search)
                    .accessibilityLabel(OrbitL10n.tr("Search"))
                    .onSubmit {
                        if !trimmedSearchQuery.isEmpty {
                            triggerGlobalSearchFromDrawer()
                        } else {
                            isSearchFocused = false
                        }
                    }
                }
                .padding(.leading, OrbitSpacing.md)
                .padding(.trailing, hasQuery ? 38 : OrbitSpacing.md)
                .frame(height: OrbitSpacing.chromeCircleSize)
                .orbitGlassSurface(
                    in: Capsule(),
                    interactive: true,
                    fallbackFill: softSurfaceFill,
                    fallbackBorder: isSearchFocused ? palette.borderStrong : palette.hairline
                )
                .frame(height: OrbitSpacing.topBarHeight)
                .contentShape(Rectangle())
                .onTapGesture {
                    isSearchFocused = true
                }
                .overlay(alignment: .trailing) {
                    if hasQuery {
                        Button {
                            OrbitHaptics.trigger(.light)
                            store.drawerSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
                        .accessibilityLabel(OrbitL10n.tr("Clear Search"))
                    }
                }

                if searchActive {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.drawerSearchQuery = ""
                        isSearchFocused = false
                    } label: {
                        Text(OrbitL10n.tr("Cancel"))
                            .font(DrawerTypography.rowTitle(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    Button {
                        OrbitHaptics.trigger(.light)
                        store.startNewSessionDraft(hostId: store.selectedHostId ?? store.hosts.first?.hostId)
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(width: OrbitSpacing.chromeCircleSize, height: OrbitSpacing.chromeCircleSize)
                            .orbitGlassSurface(
                                in: Circle(),
                                interactive: true,
                                fallbackFill: softSurfaceFill,
                                fallbackBorder: palette.hairline
                            )
                            .contentShape(.hoverEffect, Circle())
                            .hoverEffect(.highlight)
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                    .padding(.trailing, -2)
                    .accessibilityLabel(OrbitL10n.tr("New Conversation"))
                    .transition(.opacity)
                }
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: searchActive)
        .frame(height: OrbitSpacing.topBarHeight)
        .padding(.horizontal, DrawerLayout.chromeHorizontalPadding)
        .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
        .background {
            topHeaderVeil
                .ignoresSafeArea(edges: .top)
        }
    }

    func triggerGlobalSearchFromDrawer() {
        OrbitHaptics.trigger(.light)
        let q = trimmedSearchQuery
        isSearchFocused = false
        closeDrawerIfCompact()
        store.globalSearchQuery = q
        store.performGlobalSearch(query: q)
        store.presentSheetSafely(.globalSearch)
    }

    private func refreshFleetFromDrawer() async {
        OrbitHaptics.trigger(.light)
        store.reloadFleet()
        let pairedHosts = store.hosts
        if let core = store.core, !pairedHosts.isEmpty {
            let targets: [(hostId: String, shouldConnect: Bool, isOnline: Bool)] = pairedHosts.map { host in
                (
                    hostId: host.hostId,
                    shouldConnect: OrbitFormatters.shouldConnectHostOnRefresh(host.connectionState),
                    isOnline: OrbitFormatters.isHostOnline(host.connectionState)
                )
            }
            store.coreWriteQueue.async {
                for target in targets {
                    if target.shouldConnect {
                        core.connectHost(hostId: target.hostId)
                    } else if target.isOnline {
                        core.refreshHost(hostId: target.hostId)
                    }
                }
            }
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { return }
        for host in store.hosts where OrbitFormatters.isHostOnline(host.connectionState) {
            store.reloadHostDetail(host.hostId)
        }
        store.refreshSidebar()
    }

    // MARK: - Main Scrollable List (Zero Hairlines, Unified Canvas)

    private var drawerContentList: some View {
        Group {
            if chrome.state.hostCount == 0 {
                ScrollView {
                    unpairedDrawerContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                        .padding(.horizontal, DrawerLayout.rowOuterInset)
                }
                .scrollContentBackground(.hidden)
                .background(Color.clear)
                .orbitSoftScrollEdgeEffect()
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await refreshFleetFromDrawer()
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    unpairedTopHeader
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    drawerFooterBar
                }
            } else {
                pairedDrawerList
            }
        }
    }

    private func isRenderableRow(_ row: OrbitSidebarDisplayRow) -> Bool {
        switch row.kind {
        case .attentionRow, .sessionRow, .emptyProjectBanner, .organizingProgress,
             .showMoreLess, .searchGlobalButton, .searchEmptyState, .searchProjectRow:
            return true
        case .sectionHeader:
            return row.section != .projects && row.section != .search
        case let .projectHeader(projectId, _, _, _), let .inboxHeader(projectId, _, _):
            return sidebarState.projectsById[projectId] != nil
        case let .workspaceHeader(projectId, workspaceId, _), let .emptyWorkspacePlaceholder(projectId, workspaceId):
            guard sidebarState.projectsById[projectId] != nil else { return false }
            let key = OrbitSidebarProjectionBuilder.workspaceKey(projectId: projectId, workspaceId: workspaceId)
            return sidebarState.workspacesByKey[key] != nil
        }
    }

    private var pairedDrawerList: some View {
        let showingSearch = isShowingSearchResults
        let searchRows: [OrbitSidebarDisplayRow]
        var preProjectRows: [OrbitSidebarDisplayRow] = []
        var projectRows: [OrbitSidebarDisplayRow] = []
        var hasAttention = false

        if showingSearch {
            searchRows = sidebarState.rows.filter(isRenderableRow)
        } else {
            searchRows = []
            preProjectRows.reserveCapacity(16)
            projectRows.reserveCapacity(sidebarState.rows.count)
            for row in sidebarState.rows where isRenderableRow(row) {
                switch row.section {
                case .attention:
                    hasAttention = true
                    preProjectRows.append(row)
                case .pinned:
                    preProjectRows.append(row)
                case .projects:
                    projectRows.append(row)
                case .search, .searchConversations, .searchProjects:
                    break
                }
            }
        }

        return List {
            if showingSearch {
                ForEach(searchRows) { row in
                    displayRow(row, hasAttention: false)
                }
            } else {
                globalNavRows

                if !preProjectRows.isEmpty {
                    ForEach(preProjectRows) { row in
                        displayRow(row, hasAttention: hasAttention)
                    }
                }

                projectsSectionHeaderRow(hasPreProjectRows: !preProjectRows.isEmpty)

                if chrome.state.filter == .activeUnread {
                    activeUnreadFilterBannerRow
                }

                ForEach(projectRows) { row in
                    displayRow(row, hasAttention: hasAttention)
                }
            }
        }
        .listStyle(.plain)
        .orbitZeroListSectionSpacing()
        .scrollContentBackground(.hidden)
        .background(Color.clear)
        .orbitSoftScrollEdgeEffect()
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await refreshFleetFromDrawer()
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            drawerTopBar
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            drawerFooterBar
        }
        .environment(\.defaultMinListRowHeight, 16)
        .environment(\.defaultMinListHeaderHeight, 0)
    }

    @ViewBuilder
    private func displayRow(_ row: OrbitSidebarDisplayRow, hasAttention: Bool) -> some View {
        switch row.kind {
        case let .attentionRow(conversation), let .sessionRow(conversation):
            let isIndented = conversation.workspaceId != nil
            let goalLookupKey = "\(conversation.conversation.hostId)::\(conversation.conversation.agent.agentId)"
            FleetDrawerConversationRow(
                store: store,
                row: conversation,
                section: row.section,
                isIndented: isIndented,
                hasMultipleHosts: chrome.state.hostCount > 1,
                hostCompactLabel: chrome.state.hostsById[conversation.conversation.hostId]?.compactLabel,
                activeGoalStatus: chrome.state.activeGoalStatusByAgentKey[goalLookupKey],
                isCompactOverlay: isCompactOverlay,
                onRequestDelete: { hostId, agentId, title, provider in
                    confirmDeleteAgent = DeleteAgentRequest(
                        hostId: hostId,
                        agentId: agentId,
                        title: title,
                        provider: provider
                    )
                }
            )
            .equatable()
            // Keep List cell traits outside `.equatable()` so `EquatableView` never blocks trait propagation.
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                conversationLeadingSwipeActions(row: conversation)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                conversationTrailingSwipeActions(row: conversation)
            }
            .listRowInsets(EdgeInsets(
                top: 1,
                leading: DrawerLayout.rowOuterInset,
                bottom: 1,
                trailing: DrawerLayout.rowOuterInset
            ))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        case let .sectionHeader(count):
            switch row.section {
            case .attention:
                sectionHeaderRow(OrbitL10n.tr("Needs Attention"), count: count, accentColor: palette.warning, topPadding: 14)
            case .pinned:
                sectionHeaderRow(OrbitL10n.tr("Pinned"), topPadding: hasAttention ? 16 : 14)
            case .searchConversations:
                sectionHeaderRow(OrbitL10n.tr("Conversations"), topPadding: 10)
            case .searchProjects:
                sectionHeaderRow(OrbitL10n.tr("Projects"), topPadding: 16)
            case .projects, .search:
                EmptyView()
            }
        case let .emptyProjectBanner(isFiltered):
            emptyProjectBanner(isFiltered: isFiltered)
        case let .projectHeader(projectId, index, _, isCollapsed):
            if let project = sidebarState.projectsById[projectId] {
                let meta = sidebarState.projectHeaderMetaById[project.id]
                let isActiveDraft = chrome.state.normalizedDraftPathKey.map { key in
                    chrome.state.selectedHostId == project.hostId && meta?.normalizedDirectoryKeys.contains(key) == true
                } ?? false
                let projectWorkspaces = sidebarState.projectWorkspacesByProjectId[project.id]
                FleetDrawerProjectHeaderRow(
                    store: store,
                    project: project,
                    isCollapsed: isCollapsed,
                    isActiveDraft: isActiveDraft,
                    hasMultipleHosts: chrome.state.hostCount > 1,
                    host: chrome.state.hostsById[project.hostId],
                    meta: meta,
                    activeWorkspaces: projectWorkspaces?.active ?? [],
                    archivedWorkspaces: projectWorkspaces?.archived ?? [],
                    isCompactOverlay: isCompactOverlay,
                    onRenameProject: { target in
                        projectName = target.name
                        projectToRename = target
                    },
                    onConfirmRemoveProject: { target in
                        confirmRemoveProject = target
                    },
                    onConfirmArchiveWorkspace: { hostId, workspaceId, title, keepUnclassified in
                        confirmArchiveWorkspace = ArchiveWorkspaceRequest(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            title: title,
                            keepUnclassified: keepUnclassified
                        )
                    },
                    onCreateQuickWorkspace: { target, isolation in
                        createQuickWorkspaceV2(project: target, isolation: isolation)
                    },
                    onRestoreArchivedWorkspace: { hostId, workspaceId, title in
                        restoreArchivedWorkspace(hostId: hostId, workspaceId: workspaceId, title: title)
                    }
                )
                .equatable()
                .listRowInsets(EdgeInsets(
                    top: index > 0 ? 12 : 2,
                    leading: DrawerLayout.rowOuterInset,
                    bottom: 1,
                    trailing: DrawerLayout.rowOuterInset
                ))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        case let .organizingProgress(status):
            organizingProgressRow(status: status)
        case let .workspaceHeader(projectId, workspaceId, isCollapsed):
            if let project = sidebarState.projectsById[projectId],
               let workspace = sidebarState.workspacesByKey[
                   OrbitSidebarProjectionBuilder.workspaceKey(projectId: projectId, workspaceId: workspaceId)
               ] {
                workspaceHeaderRow(workspace: workspace, project: project, isCollapsed: isCollapsed)
            }
        case let .emptyWorkspacePlaceholder(projectId, workspaceId):
            if let project = sidebarState.projectsById[projectId],
               let workspace = sidebarState.workspacesByKey[
                   OrbitSidebarProjectionBuilder.workspaceKey(projectId: projectId, workspaceId: workspaceId)
               ] {
                emptyWorkspacePlaceholderRow(workspace: workspace, project: project)
            }
        case let .inboxHeader(projectId, agentIds, isCollapsed):
            if let project = sidebarState.projectsById[projectId] {
                unclassifiedInboxHeaderRow(
                    project: project,
                    count: agentIds.count,
                    isCollapsed: isCollapsed,
                    unclassifiedIds: agentIds
                )
            }
        case let .showMoreLess(projectId, hiddenCount, isExpanded):
            showMoreLessRow(projectId: projectId, hiddenCount: hiddenCount, isExpandedAll: isExpanded)
        case .searchGlobalButton:
            searchGlobalButton
        case let .searchEmptyState(query):
            searchEmptyState(query: query)
        case let .searchProjectRow(hostId, name, cwd, branch, hostDisplayName):
            searchProjectRow(hostId: hostId, name: name, cwd: cwd, branch: branch, hostDisplayName: hostDisplayName)
        }
    }
}
