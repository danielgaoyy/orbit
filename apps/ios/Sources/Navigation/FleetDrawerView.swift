import Combine
import SwiftUI
import UIKit

@MainActor
struct FleetDrawerView: View, Equatable {
    let store: OrbitIosStore
    let isCompactOverlay: Bool

    @ObservedObject private var sidebarState: OrbitSidebarState
    @StateObject private var chrome: FleetDrawerChrome

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isSearchFocused: Bool
    @State private var isSortFilterPopoverPresented: Bool = false
    @State private var isAddWorkspaceHostPickerPresented: Bool = false
    @State private var confirmArchiveWorkspace: (hostId: String, workspace: FfiSidebarWorkspaceGroup, keepUnclassified: Bool)? = nil
    @State private var confirmRemoveProject: FfiSidebarProjectGroup? = nil

    @State private var projectToRename: FfiSidebarProjectGroup?
    @State private var projectName = ""

    init(store: OrbitIosStore, isCompactOverlay: Bool) {
        self.store = store
        self.isCompactOverlay = isCompactOverlay
        _sidebarState = ObservedObject(wrappedValue: store.sidebarState)
        _chrome = StateObject(wrappedValue: FleetDrawerChrome(store: store))
    }

    nonisolated static func == (lhs: FleetDrawerView, rhs: FleetDrawerView) -> Bool {
        lhs.store === rhs.store && lhs.isCompactOverlay == rhs.isCompactOverlay
    }

    private var trimmedSearchQuery: String {
        sidebarState.drawerSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var softSurfaceFill: Color {
        palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055)
    }

    private var selectedRowFill: Color {
        palette.isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.06)
    }

    var body: some View {
        VStack(spacing: 0) {
            if chrome.state.hostCount != 0 {
                drawerTopBar
                if trimmedSearchQuery.isEmpty {
                    pinnedTopGlobalNavSection
                    OrbitHairline()
                        .padding(.horizontal, OrbitSpacing.lg)
                    pinnedProjectsSectionHeader
                }
            } else {
                unpairedTopHeader
            }

            drawerContentList

            drawerFooterBar
        }
        .background(drawerSurfaceBackground)
        .onReceive(store.$isDrawerOpen.removeDuplicates()) { isOpen in
            if isCompactOverlay && !isOpen && isSearchFocused { isSearchFocused = false }
        }
        .confirmationDialog(
            confirmArchiveWorkspace?.keepUnclassified == true
                ? OrbitL10n.fmt("Dissolve \"%@\"?", confirmArchiveWorkspace?.workspace.title ?? "")
                : OrbitL10n.fmt("Archive \"%@\"?", confirmArchiveWorkspace?.workspace.title ?? ""),
            isPresented: Binding(
                get: { confirmArchiveWorkspace != nil },
                set: { if !$0 { confirmArchiveWorkspace = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let req = confirmArchiveWorkspace {
                Button(
                    req.keepUnclassified
                        ? OrbitL10n.tr("Dissolve Workspace")
                        : OrbitL10n.tr("Archive Workspace & Sessions"),
                    role: .destructive
                ) {
                    confirmArchiveWorkspace = nil
                    archiveProjectWorkspace(
                        hostId: req.hostId,
                        workspaceId: req.workspace.workspaceId,
                        keepUnclassified: req.keepUnclassified
                    )
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                confirmArchiveWorkspace = nil
            }
        } message: {
            Text(
                confirmArchiveWorkspace?.keepUnclassified == true
                    ? OrbitL10n.tr("Conversations will be kept in Unassigned.")
                    : OrbitL10n.tr("All conversations in this workspace will be archived.")
            )
        }
        .alert(
            OrbitL10n.tr("Remove Project?"),
            isPresented: Binding(
                get: { confirmRemoveProject != nil },
                set: { if !$0 { confirmRemoveProject = nil } }
            )
        ) {
            if let proj = confirmRemoveProject, let pinnedId = proj.pinnedProjectId {
                Button(OrbitL10n.tr("Remove Project"), role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    confirmRemoveProject = nil
                    store.deleteProject(pinnedId, hostId: proj.hostId)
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
            TextField("Title", text: $projectName)
            Button("Save") {
                if let project = projectToRename, let projectId = project.pinnedProjectId {
                    store.renameProject(projectId: projectId, newName: projectName, hostId: project.hostId)
                }
                projectToRename = nil
            }
            Button("Cancel", role: .cancel) { projectToRename = nil }
        }
    }

    // MARK: - Pinned Top Global Nav (Automations -> Personal Agent) & Pinned Projects Header (H-02)

    private var pinnedTopGlobalNavSection: some View {
        let isPersonalAgentSelected = !chrome.state.isShowingGlobalOverview && chrome.state.isPersonalAgentSelected
        let isOverviewSelected = chrome.state.isShowingGlobalOverview
        let isAutomationsSelected = chrome.state.isAutomationsSelected
        let pendingCount = chrome.state.pendingApprovals
        let hasRouterAgent = chrome.state.hasRouterAgent

        return VStack(spacing: 2) {
            // 1. Automations (matches Desktop & Harmony top global nav order)
            Button {
                OrbitHaptics.trigger(.selection)
                if isCompactOverlay {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                        store.isDrawerOpen = false
                    }
                }
                store.presentSheetSafely(.automations)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isAutomationsSelected ? palette.fgPrimary : palette.fgSecondary)
                        .frame(width: 16, height: 16)

                    Text(OrbitL10n.tr("Automations"))
                        .font(OrbitTypography.rowTitle(isAutomationsSelected ? .semibold : .medium))
                        .foregroundStyle(isAutomationsSelected ? palette.fgPrimary : palette.fgPrimary.opacity(0.90))
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if chrome.state.activeScheduleCount > 0 {
                        Text("\(chrome.state.activeScheduleCount)")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.direct)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(palette.direct.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isAutomationsSelected ? selectedRowFill : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 2. Personal Agent (calls markAgentReadOnCore when opened)
            HStack(spacing: 4) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    if let candidate = store.routerHostCandidates.first(where: { $0.routerEnabled && $0.activeRouterAgentId != nil }),
                       let routerAgentId = candidate.activeRouterAgentId {
                        store.markAgentReadOnCore(hostId: candidate.hostId, agentId: routerAgentId)
                    }
                    store.openPersonalAgentOrOverview()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle((isPersonalAgentSelected || isOverviewSelected) ? palette.fgPrimary : palette.fgSecondary)
                            .frame(width: 16, height: 16)

                        Text(OrbitL10n.tr("Personal Agent"))
                            .font(OrbitTypography.rowTitle((isPersonalAgentSelected || isOverviewSelected) ? .semibold : .medium))
                            .foregroundStyle((isPersonalAgentSelected || isOverviewSelected) ? palette.fgPrimary : palette.fgPrimary.opacity(0.90))
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if pendingCount > 0 {
                            Text("\(pendingCount)")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(palette.warning.opacity(0.15), in: Capsule())
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, hasRouterAgent ? 4 : 10)
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if hasRouterAgent {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.openGlobalOverview()
                    } label: {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(isOverviewSelected ? palette.fgPrimary : palette.fgMuted)
                            .frame(width: 30, height: 32)
                            .background(
                                isOverviewSelected ? palette.subtleFill : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Overview"))
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill((isPersonalAgentSelected || isOverviewSelected) ? selectedRowFill : Color.clear)
            )
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.bottom, OrbitSpacing.sm)
    }

    private var pinnedProjectsSectionHeader: some View {
        let hasCustomSortOrFilter = chrome.state.filter != .all || chrome.state.sort != .recent
        return HStack(spacing: 4) {
            Text(OrbitL10n.tr("Projects"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)

            Spacer()

            Button {
                OrbitHaptics.trigger(.selection)
                isSortFilterPopoverPresented.toggle()
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(hasCustomSortOrFilter ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())

                    if hasCustomSortOrFilter {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5, height: 5)
                            .offset(x: -5, y: 5)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Sort and Filter Projects"))
            .orbitCompactPopover(
                isPresented: $isSortFilterPopoverPresented,
                arrowEdge: .top,
                palette: palette
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    OrbitPopoverSectionHeader(title: OrbitL10n.tr("Sort by"))

                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(OrbitSidebarProjectSort.allCases) { option in
                            OrbitPopoverOptionRow(
                                title: OrbitL10n.tr(option.label),
                                systemImage: sortOptionIcon(option),
                                isSelected: chrome.state.sort == option
                            ) {
                                OrbitHaptics.trigger(.selection)
                                store.sidebarProjectSort = option
                                isSortFilterPopoverPresented = false
                            }
                        }
                    }

                    OrbitHairline()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)

                    OrbitPopoverSectionHeader(title: OrbitL10n.tr("Show"))

                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(OrbitSidebarThreadFilter.allCases) { option in
                            OrbitPopoverOptionRow(
                                title: OrbitL10n.tr(option.label),
                                systemImage: filterOptionIcon(option),
                                isSelected: chrome.state.filter == option
                            ) {
                                OrbitHaptics.trigger(.selection)
                                store.sidebarThreadFilter = option
                                isSortFilterPopoverPresented = false
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(width: 228)
            }

            Button {
                OrbitHaptics.trigger(.selection)
                if chrome.state.hostCount == 0 {
                    if isCompactOverlay {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                            store.isDrawerOpen = false
                        }
                    }
                    store.presentSheetSafely(.qrPair)
                } else if chrome.state.hostCount == 1, let onlyHostId = chrome.state.firstHostId {
                    if isCompactOverlay {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                            store.isDrawerOpen = false
                        }
                    }
                    store.openDirectoryBrowser(hostId: onlyHostId)
                } else {
                    isAddWorkspaceHostPickerPresented.toggle()
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Add Workspace"))
            .orbitCompactPopover(
                isPresented: $isAddWorkspaceHostPickerPresented,
                arrowEdge: .top,
                palette: palette
            ) {
                OrbitHostPickerPopover(
                    store: store,
                    showPairingActions: false,
                    onSelectHost: { hostId in
                        OrbitHaptics.trigger(.selection)
                        isAddWorkspaceHostPickerPresented = false
                        if isCompactOverlay {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                                store.isDrawerOpen = false
                            }
                        }
                        store.openDirectoryBrowser(hostId: hostId)
                    },
                    title: OrbitL10n.tr("Add project from")
                )
            }
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.sm)
        .padding(.bottom, OrbitSpacing.xs)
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

    // MARK: - Top Bar: Single Row `[ 🔍 Search ]  [ ✎ ]`

    private var drawerTopBar: some View {
        HStack(spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgMuted)

                TextField(
                    "",
                    text: Binding(
                        get: { sidebarState.drawerSearchQuery },
                        set: { store.drawerSearchQuery = $0 }
                    ),
                    prompt: Text("Search").foregroundColor(palette.fgMuted.opacity(0.65))
                )
                .focused($isSearchFocused)
                .font(OrbitTypography.body(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)

                if !sidebarState.drawerSearchQuery.isEmpty {
                    Button {
                        store.hapticLight()
                        store.drawerSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.leading, OrbitSpacing.md)
            .padding(.trailing, sidebarState.drawerSearchQuery.isEmpty ? OrbitSpacing.md : 4)
            .frame(height: 38)
            .background(softSurfaceFill, in: Capsule())

            Button {
                store.hapticLight()
                store.startNewSessionDraft(hostId: store.selectedHostId ?? store.hosts.first?.hostId)
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: 38, height: 38)
                    .background(softSurfaceFill, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Conversation")
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.top, OrbitSpacing.sm)
        .padding(.bottom, OrbitSpacing.sm)
    }

    private var unpairedTopHeader: some View {
        HStack {
            Text("Orbit")
                .font(OrbitTypography.title)
                .foregroundStyle(palette.fgPrimary)
            Spacer()
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.top, OrbitSpacing.md)
        .padding(.bottom, OrbitSpacing.xs)
    }

    // MARK: - Main Scrollable List (Zero Hairlines, Transparent Backing)

    private var drawerContentList: some View {
        let projectsWithCuratedWorkspaces = Set<String>(sidebarState.projectsById.values.compactMap { project in
            project.workspaces.contains { $0.isCurated || $0.isMultiAgent } ? project.id : nil
        })
        return List {
            if chrome.state.hostCount == 0 {
                unpairedDrawerContent
            } else {
                ForEach(sidebarState.rows) { row in
                    displayRow(row, projectsWithCuratedWorkspaces: projectsWithCuratedWorkspaces)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.clear)
        .orbitSoftScrollEdgeEffect()
        .scrollDismissesKeyboard(.interactively)
        .environment(\.defaultMinListRowHeight, 22)
    }

    @ViewBuilder
    private var unpairedDrawerContent: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            Text(
                chrome.state.hasLocalDaemon
                    ? "Local Orbit daemon detected on this Mac."
                    : "Pair your workstation or Linux devbox to inspect projects and live conversations."
            )
            .font(OrbitTypography.subhead(.regular))
            .foregroundStyle(palette.fgSecondary)

            if chrome.state.hasLocalDaemon {
                Button {
                    _ = store.connectLocalSimulatorHost()
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                            .font(OrbitTypography.iconSmall)
                        Text("Connect Local Host")
                            .font(OrbitTypography.subhead(.medium))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(height: 40)
                    .background(palette.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, OrbitSpacing.lg)
        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func displayRow(_ row: OrbitSidebarDisplayRow, projectsWithCuratedWorkspaces: Set<String>) -> some View {
        switch row.kind {
        case let .attentionRow(conversation), let .sessionRow(conversation):
            let isIndented = conversation.workspaceId != nil || (
                row.section == .projects && conversation.projectId.map(projectsWithCuratedWorkspaces.contains) == true
            )
            FleetDrawerConversationRow(
                store: store,
                row: conversation,
                section: row.section,
                isIndented: isIndented,
                hasMultipleHosts: chrome.state.hostCount > 1,
                isCompactOverlay: isCompactOverlay
            )
            .equatable()
        case let .sectionHeader(count):
            switch row.section {
            case .attention:
                sectionHeaderRow(OrbitL10n.tr("Needs Attention"), count: count, accentColor: palette.warning, topPadding: 4)
            case .pinned:
                sectionHeaderRow(OrbitL10n.tr("Pinned"), topPadding: 12)
            case .searchConversations:
                sectionHeaderRow(OrbitL10n.tr("Conversations"))
            case .searchProjects:
                sectionHeaderRow(OrbitL10n.tr("Projects"), topPadding: 14)
            case .projects, .search:
                EmptyView()
            }
        case let .emptyProjectBanner(isFiltered):
            emptyProjectBanner(isFiltered: isFiltered)
        case let .projectHeader(projectId, _, _, isCollapsed):
            if let project = sidebarState.projectsById[projectId] {
                projectHeaderRow(project: project, isCollapsed: isCollapsed)
            }
        case let .organizingProgress(status):
            organizingProgressRow(status: status)
        case let .workspaceHeader(projectId, workspaceId, isCollapsed):
            if let project = sidebarState.projectsById[projectId],
               let workspace = project.workspaces.first(where: { $0.workspaceId == workspaceId }) {
                workspaceHeaderRow(workspace: workspace, project: project, isCollapsed: isCollapsed)
            }
        case let .emptyWorkspacePlaceholder(projectId, workspaceId):
            if let project = sidebarState.projectsById[projectId],
               let workspace = project.workspaces.first(where: { $0.workspaceId == workspaceId }) {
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

    private var searchGlobalButton: some View {
        Button {
            store.hapticLight()
            let q = trimmedSearchQuery
            if isCompactOverlay {
                store.isDrawerOpen = false
            }
            store.globalSearchQuery = q
            store.performGlobalSearch(query: q)
            store.activeSheet = .globalSearch
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.primary)
                    .frame(width: 16, height: 16)

                Text(OrbitL10n.tr("Search across all hosts"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 6, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func searchEmptyState(query: String) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text("No matches for \"\(query)\"")
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)

            Button {
                store.hapticLight()
                store.drawerSearchQuery = ""
            } label: {
                Text("Clear search")
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.primary)
                    .frame(minHeight: 32, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, OrbitSpacing.md)
        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func searchProjectRow(
        hostId: String, name: String, cwd: String, branch: String?, hostDisplayName: String?
    ) -> some View {
        Button {
            store.startNewSessionDraft(cwd: cwd, hostId: hostId)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 16, height: 16)

                Text(name)
                    .font(OrbitTypography.body(.medium))
                    .foregroundStyle(palette.fgPrimary.opacity(0.90))
                    .lineLimit(1)

                if chrome.state.hostCount > 1,
                   let hostName = hostDisplayName,
                   !hostName.isEmpty {
                    Text(hostName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(softSurfaceFill, in: Capsule())
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let br = branch, !br.isEmpty {
                    Text(br)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func emptyProjectBanner(isFiltered: Bool) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(isFiltered ? "No active or unread conversations" : "No projects yet")
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)

            if isFiltered {
                Button {
                    store.hapticLight()
                    store.sidebarThreadFilter = .all
                } label: {
                    Text("Show all conversations")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.primary)
                        .frame(minHeight: 32, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, OrbitSpacing.sm)
        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func organizingProgressRow(status: FfiWorkspaceOrganizeStatus) -> some View {
        HStack(spacing: 8) {
            OrbitSpinnerRingView(color: palette.accentViolet, size: 11.5)
            Text(status.message.isEmpty ? "AI organizing workspaces…" : status.message)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.accentViolet)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 22)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .background(palette.accentViolet.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 2, trailing: 10))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func workspaceHeaderRow(
        workspace: FfiSidebarWorkspaceGroup,
        project: FfiSidebarProjectGroup,
        isCollapsed: Bool
    ) -> some View {
        let extraDirs = Array(project.directories.dropFirst())

        return HStack(spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    store.toggleWorkspaceCollapsed(workspace.workspaceId)
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 10)

                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.accentViolet)

                    Text(workspace.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary.opacity(0.92))
                        .lineLimit(1)

                    if workspace.peerCount > 0 {
                        Text("\(workspace.peerCount)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }

                    Spacer(minLength: 2)
                }
                .padding(.leading, 14)
                .padding(.vertical, 5)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            let hasAwaitingPermission = workspace.conversations.contains { $0.agent.isAwaitingPermission }
            let hasForegroundRunning = workspace.conversations.contains { $0.agent.isForegroundRunning || $0.agent.isAsyncWorkRunning }
            let hasUnreadSettled = workspace.conversations.contains {
                $0.agent.attentionLabel == "manual_unread"
                    || $0.agent.attentionLabel == "error"
                    || ($0.isUnread && !$0.agent.isSessionInFlight)
            }
            if hasAwaitingPermission || workspace.hasConflict {
                Circle().fill(palette.warning).frame(width: 6, height: 6)
            } else if hasForegroundRunning {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 11)
            } else if hasUnreadSettled {
                Circle().fill(palette.accentSky).frame(width: 5.5, height: 5.5)
            }

            Button {
                if isCompactOverlay { store.isDrawerOpen = false }
                store.openWorkspaceBoard(workspaceId: workspace.workspaceId, hostId: project.hostId)
            } label: {
                Image(systemName: "doc.richtext")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Board for \(workspace.title)")

            Button {
                store.startNewSessionDraft(
                    cwd: workspace.cwd,
                    extraDirs: extraDirs,
                    workspaceId: workspace.workspaceId,
                    hostId: project.hostId
                )
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Session in \(workspace.title)")
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(palette.accentViolet.opacity(palette.isDark ? 0.08 : 0.05))
        )
        .contextMenu {
            Button {
                store.startNewSessionDraft(
                    cwd: workspace.cwd,
                    extraDirs: extraDirs,
                    workspaceId: workspace.workspaceId,
                    hostId: project.hostId
                )
            } label: {
                Label("New Conversation in Workspace", systemImage: "square.and.pencil")
            }

            Button {
                if isCompactOverlay { store.isDrawerOpen = false }
                store.openWorkspaceBoard(workspaceId: workspace.workspaceId, hostId: project.hostId)
            } label: {
                Label("Open Mission Board", systemImage: "doc.richtext")
            }

            Button {
                if isCompactOverlay { store.isDrawerOpen = false }
                store.activeSheet = .spawnPeer(workspaceId: workspace.workspaceId, hostId: project.hostId)
            } label: {
                Label("Add Workspace Peer", systemImage: "person.badge.plus")
            }

            if !project.hostId.isEmpty {
                Button {
                    store.renameTarget = .workspace(
                        hostId: project.hostId,
                        workspaceId: workspace.workspaceId,
                        currentTitle: workspace.title
                    )
                } label: {
                    Label("Rename Workspace", systemImage: "pencil")
                }
            }

            let otherWorkspaces = project.workspaces.filter {
                ($0.isCurated || $0.isMultiAgent) && $0.workspaceId != workspace.workspaceId
            }
            if !otherWorkspaces.isEmpty {
                Menu {
                    ForEach(otherWorkspaces) { target in
                        Button(target.title) {
                            store.mergeWorkspaces(
                                sourceWorkspaceId: workspace.workspaceId,
                                targetWorkspaceId: target.workspaceId,
                                hostId: project.hostId
                            )
                        }
                    }
                } label: {
                    Label("Merge Into…", systemImage: "arrow.triangle.merge")
                }
            }

            Divider()

            Button {
                confirmArchiveWorkspace = (hostId: project.hostId, workspace: workspace, keepUnclassified: true)
            } label: {
                Label(OrbitL10n.tr("Dissolve (Keep Sessions)"), systemImage: "tray")
            }

            Button(role: .destructive) {
                confirmArchiveWorkspace = (hostId: project.hostId, workspace: workspace, keepUnclassified: false)
            } label: {
                Label(OrbitL10n.tr("Archive Workspace & Sessions"), systemImage: "archivebox")
            }
        }
        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 1, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func emptyWorkspacePlaceholderRow(
        workspace: FfiSidebarWorkspaceGroup,
        project: FfiSidebarProjectGroup
    ) -> some View {
        Button {
            store.startNewSessionDraft(
                cwd: workspace.cwd,
                extraDirs: Array(project.directories.dropFirst()),
                workspaceId: workspace.workspaceId,
                hostId: project.hostId
            )
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 11.5))
                Text("Start first conversation")
                    .font(OrbitTypography.meta(.regular))
                Spacer()
            }
            .foregroundStyle(palette.fgMuted)
            .padding(.leading, 32)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 2, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func unclassifiedInboxHeaderRow(
        project: FfiSidebarProjectGroup,
        count: Int,
        isCollapsed: Bool,
        unclassifiedIds: [String]
    ) -> some View {
        HStack(spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    store.toggleInboxCollapsed(projectId: project.id, currentlyCollapsed: isCollapsed)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 10)

                    Image(systemName: "tray")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)

                    Text("Unassigned (\(count))")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)

                    Spacer(minLength: 2)
                }
                .padding(.leading, 14)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                store.organizeProjectWorkspaces(
                    projectRoot: project.primaryCwd,
                    agentIds: unclassifiedIds,
                    autoApply: true,
                    hostId: project.hostId
                )
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("AI Organize")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(palette.accentViolet)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(palette.accentViolet.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 1, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: - Section & Project Headers

    private func sectionHeaderRow(
        _ title: String,
        count: Int? = nil,
        accentColor: Color? = nil,
        topPadding: CGFloat = 6
    ) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Text(title)
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(accentColor ?? palette.fgMuted)

            if let count = count, count > 0 {
                Text("\(count)")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle((accentColor ?? palette.fgMuted).opacity(0.85))
            }

            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.top, topPadding)
        .padding(.bottom, 2)
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func projectHeaderRow(
        project: FfiSidebarProjectGroup,
        isCollapsed: Bool
    ) -> some View {
        let hostId = project.hostId
        let conversations = project.conversations
        let extraDirs = Array(project.directories.dropFirst())
        let hasCollapsedApproval = isCollapsed && conversations.contains { $0.agent.isAwaitingPermission }
        let hasCollapsedRunning = isCollapsed && !hasCollapsedApproval && conversations.contains { $0.agent.isForegroundRunning || $0.agent.isAsyncWorkRunning }
        let hasCollapsedUnread = isCollapsed
            && !hasCollapsedApproval
            && !hasCollapsedRunning
            && conversations.contains {
                $0.agent.attentionLabel == "manual_unread"
                    || $0.agent.attentionLabel == "error"
                    || ($0.isUnread && !$0.agent.isSessionInFlight)
            }
        let isActiveDraft = chrome.state.draftCwd.map { cwd in
            chrome.state.selectedHostId == hostId && project.directories.contains {
                OrbitFormatters.arePathsEquivalent($0, cwd)
            }
        } ?? false
        let projectWorkspaces = sidebarState.projectWorkspacesByProjectId[project.id]
        let projectActiveWorkspaces = projectWorkspaces?.active ?? []
        let projectArchivedWorkspaces = projectWorkspaces?.archived ?? []
        let projectHost = chrome.state.hostsById[hostId]

        return HStack(spacing: 4) {
            Button {
                OrbitHaptics.trigger(.selection)
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    store.toggleProjectCollapsed(project.id)
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 10)

                    Image(systemName: isCollapsed ? "folder" : "folder.fill")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 16, height: 16)

                    Text(project.name)
                        .font(OrbitTypography.rowTitle(.medium))
                        .foregroundStyle(palette.fgPrimary.opacity(0.92))
                        .lineLimit(1)

                    if chrome.state.hostCount > 1,
                       let host = projectHost,
                       !host.displayName.isEmpty {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(palette.connectionColor(host.connectionState))
                                .frame(width: 5.5, height: 5.5)
                            Text(host.displayName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(palette.subtleFill, in: Capsule())
                        .frame(maxWidth: 96, alignment: .leading)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.leading, 8)
                .padding(.vertical, 6)
                .frame(minHeight: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if hasCollapsedApproval {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .padding(.trailing, 2)
            } else if hasCollapsedRunning {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 12)
                    .padding(.trailing, 2)
            } else if hasCollapsedUnread {
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 7, height: 7)
                    .padding(.trailing, 2)
            }

            Button {
                OrbitHaptics.trigger(.selection)
                store.startNewSessionDraft(cwd: project.primaryCwd, extraDirs: extraDirs, hostId: hostId)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Conversation in \(project.name)")
        }
        .padding(.trailing, 0)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isActiveDraft ? selectedRowFill.opacity(0.55) : Color.clear)
        )
        .contextMenu {
            if let host = projectHost, host.connectionState == .disconnected {
                Section {
                    Button {
                        OrbitHaptics.trigger(.action)
                        store.reconnectHost(hostId)
                    } label: {
                        Label(OrbitL10n.fmt("Reconnect %@", host.displayName), systemImage: "arrow.clockwise")
                    }
                }
            }

            // Group 1: Session & Directory Actions (Desktop SharedProjectMenu parity, H-03)
            Section {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.startNewSessionDraft(cwd: project.primaryCwd, extraDirs: extraDirs, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("New Session Here"), systemImage: "square.and.pencil")
                }

                Button {
                    OrbitHaptics.trigger(.selection)
                    if isCompactOverlay { store.isDrawerOpen = false }
                    store.openDirectoryBrowser(initialPath: project.primaryCwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Open Directory"), systemImage: "folder")
                }

                Menu {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        if isCompactOverlay { store.isDrawerOpen = false }
                        store.presentSheetSafely(.createWorkspace(
                            hostId: hostId,
                            projectRoot: project.primaryCwd,
                            projectName: project.name,
                            isGitRepo: project.isGitRepo,
                            moveAgentId: nil
                        ))
                    } label: {
                        Label(OrbitL10n.tr("Configure Workspace…"), systemImage: "slider.horizontal.3")
                    }

                    Button {
                        createQuickWorkspaceV2(project: project, isolation: .local)
                    } label: {
                        Label(OrbitL10n.tr("New Local Workspace"), systemImage: "square.stack.3d.up")
                    }

                    if project.isGitRepo {
                        Button {
                            createQuickWorkspaceV2(project: project, isolation: .worktree)
                        } label: {
                            Label(OrbitL10n.tr("New Worktree Workspace"), systemImage: "arrow.triangle.branch")
                        }
                    }
                } label: {
                    Label(OrbitL10n.tr("Create Workspace"), systemImage: "plus.rectangle.on.folder")
                }

                if project.pinnedProjectId != nil {
                    Button {
                        projectName = project.name
                        projectToRename = project
                    } label: {
                        Label(OrbitL10n.tr("Rename Project"), systemImage: "pencil")
                    }
                } else {
                    Button {
                        store.pinProject(name: project.name, directories: [project.primaryCwd], hostId: hostId)
                    } label: {
                        Label(OrbitL10n.tr("Pin Project"), systemImage: "pin")
                    }
                }
            }

            // Group 2: Active & Archived Workspaces (H-03, project.workspaceIds parity)
            if !projectActiveWorkspaces.isEmpty || !projectArchivedWorkspaces.isEmpty {
                Menu {
                    if !projectActiveWorkspaces.isEmpty {
                        Section(OrbitL10n.tr("Active Workspaces")) {
                            ForEach(projectActiveWorkspaces, id: \.workspaceId) { ws in
                                Menu {
                                    Button {
                                        store.startNewSessionDraft(
                                            cwd: ws.cwd,
                                            extraDirs: extraDirs,
                                            workspaceId: ws.workspaceId,
                                            hostId: hostId
                                        )
                                    } label: {
                                        Label(OrbitL10n.tr("New Session Here"), systemImage: "square.and.pencil")
                                    }

                                    Button {
                                        store.renameTarget = .workspace(
                                            hostId: project.hostId,
                                            workspaceId: ws.workspaceId,
                                            currentTitle: ws.title
                                        )
                                    } label: {
                                        Label(OrbitL10n.tr("Rename Workspace"), systemImage: "pencil")
                                    }

                                    Button {
                                        archiveProjectWorkspace(
                                            hostId: project.hostId,
                                            workspaceId: ws.workspaceId,
                                            keepUnclassified: true
                                        )
                                    } label: {
                                        Label(OrbitL10n.tr("Dissolve (Keep Sessions)"), systemImage: "tray")
                                    }

                                    Button(role: .destructive) {
                                        archiveProjectWorkspace(
                                            hostId: project.hostId,
                                            workspaceId: ws.workspaceId,
                                            keepUnclassified: false
                                        )
                                    } label: {
                                        Label(OrbitL10n.tr("Archive Workspace"), systemImage: "archivebox")
                                    }
                                } label: {
                                    Label(
                                        ws.title.isEmpty ? OrbitFormatters.shortPath(ws.cwd) : ws.title,
                                        systemImage: ws.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up"
                                    )
                                }
                            }
                        }
                    }

                    if !projectArchivedWorkspaces.isEmpty {
                        Section(OrbitL10n.tr("Archived Workspaces")) {
                            ForEach(projectArchivedWorkspaces, id: \.workspaceId) { ws in
                                Button {
                                    restoreArchivedWorkspace(
                                        hostId: project.hostId,
                                        workspaceId: ws.workspaceId,
                                        title: ws.title
                                    )
                                } label: {
                                    Label(
                                        OrbitL10n.fmt("Restore %@", ws.title.isEmpty ? OrbitFormatters.shortPath(ws.cwd) : ws.title),
                                        systemImage: "arrow.uturn.backward"
                                    )
                                }
                            }
                        }
                    }
                } label: {
                    Label(OrbitL10n.tr("Workspaces"), systemImage: "square.stack.3d.up")
                }
            }

            // Group 3: Organization & Tools
            Section {
                if !project.unclassifiedConversations.isEmpty {
                    Button {
                        store.organizeProjectWorkspaces(
                            projectRoot: project.primaryCwd,
                            agentIds: project.unclassifiedConversations.map(\.agent.agentId),
                            autoApply: true,
                            hostId: hostId
                        )
                    } label: {
                        Label(OrbitL10n.tr("AI Organize Workspaces"), systemImage: "sparkles")
                    }
                }

                Button {
                    if isCompactOverlay { store.isDrawerOpen = false }
                    store.selectWorkspaceDirectory(project.primaryCwd, hostId: hostId)
                    store.openWorkspaceFiles(hostId: hostId, rootCwd: project.primaryCwd)
                } label: {
                    Label(OrbitL10n.tr("Files"), systemImage: "doc.text.magnifyingglass")
                }

                Button {
                    store.inspectGitDiff(inCwd: project.primaryCwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Git Review"), systemImage: "arrow.left.arrow.right")
                }

                Button {
                    store.openTerminal(inCwd: project.primaryCwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Terminal"), systemImage: "terminal")
                }

                Button {
                    store.copyPathToClipboard(project.primaryCwd)
                } label: {
                    Label(OrbitL10n.tr("Copy Path"), systemImage: "square.on.square")
                }

                let hostProjects = sidebarState.rows.compactMap { row -> FfiSidebarProjectGroup? in
                    guard case let .projectHeader(projectId, _, _, _) = row.kind,
                          let candidate = sidebarState.projectsById[projectId], candidate.hostId == hostId else { return nil }
                    return candidate
                }
                if let index = hostProjects.firstIndex(where: { $0.id == project.id }) {
                    if index > 0 {
                        Button {
                            store.moveProject(sortOrderKey: project.sortOrderKey, offset: -1, within: hostProjects, hostId: hostId)
                        } label: {
                            Label(OrbitL10n.tr("Move Project Up"), systemImage: "arrow.up")
                        }
                    }
                    if index + 1 < hostProjects.count {
                        Button {
                            store.moveProject(sortOrderKey: project.sortOrderKey, offset: 1, within: hostProjects, hostId: hostId)
                        } label: {
                            Label(OrbitL10n.tr("Move Project Down"), systemImage: "arrow.down")
                        }
                    }
                }
            }

            // Group 4: Destructive Project Management
            if let pinnedId = project.pinnedProjectId {
                Section {
                    Button {
                        store.unpinProject(pinnedId, hostId: project.hostId)
                    } label: {
                        Label(OrbitL10n.tr("Unpin Project"), systemImage: "pin.slash")
                    }

                    Button(role: .destructive) {
                        confirmRemoveProject = project
                    } label: {
                        Label(OrbitL10n.tr("Remove Project"), systemImage: "trash")
                    }
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func showMoreLessRow(projectId: String, hiddenCount: Int, isExpandedAll: Bool) -> some View {
        Button {
            store.hapticLight()
            withAnimation(.easeInOut(duration: 0.16)) {
                if isExpandedAll {
                    store.expandedMoreProjectIds.remove(projectId)
                } else {
                    store.expandedMoreProjectIds.insert(projectId)
                }
            }
        } label: {
            HStack(spacing: 10) {
                Color.clear
                    .frame(width: 16, height: 16)

                Text(isExpandedAll ? "Show less" : "Show \(hiddenCount) more…")
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted.opacity(0.80))

                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 2, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: - Bottom Bar: Desktop-Parity Settings + Conditional Fleet Health Pill + Archived

    private var drawerFooterBar: some View {
        let health = chrome.state.fleetHealth
        let archivedCount = chrome.state.archivedCount
        return HStack(spacing: OrbitSpacing.sm) {
            if chrome.state.hostCount == 0 {
                Button {
                    store.hapticLight()
                    if isCompactOverlay {
                        store.isDrawerOpen = false
                    }
                    store.presentSheetSafely(.qrPair)
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(OrbitTypography.iconSmall)
                        Text(OrbitL10n.tr("Pair Host"))
                            .font(OrbitTypography.subhead(.medium))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .frame(maxWidth: .infinity, minHeight: 38, maxHeight: 38)
                    .background(softSurfaceFill, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    openDrawerSettings(initialSection: nil)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 38, height: 38)
                        .background(softSurfaceFill, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("orbit.drawer.settingsButton")
                .accessibilityLabel(OrbitL10n.tr("Settings"))
            } else {
                Button {
                    openDrawerSettings(initialSection: nil)
                } label: {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)

                            if chrome.state.hasOutdatedHosts {
                                Circle()
                                    .fill(palette.accentSky)
                                    .frame(width: 6.5, height: 6.5)
                                    .offset(x: 3, y: -2)
                            }
                        }

                        Text(OrbitL10n.tr("Settings"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 38, maxHeight: 38)
                    .background(softSurfaceFill, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("orbit.drawer.settingsButton")
                .accessibilityLabel(OrbitL10n.tr("Settings"))

                if health.shouldShowPill {
                    let dotColor: Color = {
                        if health.offline == health.total { return palette.danger }
                        if health.offline > 0 || health.connecting > 0 { return palette.warning }
                        return palette.direct
                    }()
                    let pillLabel: String = {
                        if health.total > 1 { return "\(health.online)/\(health.total)" }
                        if health.offline > 0 { return OrbitL10n.tr("Offline") }
                        return OrbitL10n.tr("Connecting")
                    }()
                    Button {
                        openDrawerSettings(initialSection: "hosts")
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 6.5, height: 6.5)
                            Text(pillLabel)
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .frame(minHeight: 38, maxHeight: 38)
                        .background(softSurfaceFill, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("orbit.drawer.fleetHealthPill")
                    .accessibilityLabel(OrbitL10n.tr("Manage Hosts"))
                }

                // Archived Threads Circle Button (retained per UX contract, spanning all hosts)
                Button {
                    OrbitHaptics.trigger(.selection)
                    if isCompactOverlay {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                            store.isDrawerOpen = false
                        }
                    }
                    store.presentSheetSafely(.archivedThreads)
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(width: 38, height: 38)
                            .background(softSurfaceFill, in: Circle())
                            .contentShape(Circle())

                        if archivedCount > 0 {
                            Text("\(min(archivedCount, 99))")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(palette.onPrimary)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(palette.fgMuted, in: Capsule())
                                .offset(x: 3, y: -2)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    archivedCount > 0
                        ? OrbitL10n.fmt("Archived Conversations (%d)", archivedCount)
                        : OrbitL10n.tr("Archived Conversations")
                )
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.top, 6)
        .padding(.bottom, OrbitSpacing.sm + 4)
    }

    private func openDrawerSettings(initialSection: String?) {
        OrbitHaptics.trigger(.selection)
        if isCompactOverlay {
            OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                store.isDrawerOpen = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                store.openSettings(initialSection: initialSection)
            }
        } else {
            store.openSettings(initialSection: initialSection)
        }
    }

    // MARK: - Sidebar Helpers & Wave 0 Workspace v2 Actions

    private func createQuickWorkspaceV2(
        project: FfiSidebarProjectGroup,
        isolation: FfiWorkspaceIsolation
    ) {
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.createWorkspaceV2(
                hostId: project.hostId,
                sourceCwd: project.primaryCwd,
                title: nil,
                isolation: isolation,
                worktreeMode: .branchOff
            )
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(project.hostId)
                store.showToast(
                    isolation == .worktree
                        ? OrbitL10n.tr("Created worktree workspace")
                        : OrbitL10n.tr("Created workspace")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    private func archiveProjectWorkspace(
        hostId: String,
        workspaceId: String,
        keepUnclassified: Bool
    ) {
        OrbitHaptics.trigger(.warning)
        Task { @MainActor in
            let outcome = await store.archiveWorkspaceV2(
                hostId: hostId,
                workspaceId: workspaceId,
                keepAgentsUnclassified: keepUnclassified
            )
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(hostId)
                store.showToast(
                    keepUnclassified
                        ? OrbitL10n.tr("Dissolved workspace")
                        : OrbitL10n.tr("Archived workspace")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    private func restoreArchivedWorkspace(
        hostId: String,
        workspaceId: String,
        title: String
    ) {
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.unarchiveWorkspace(hostId: hostId, workspaceId: workspaceId)
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(hostId)
                store.showToast(
                    title.isEmpty
                        ? OrbitL10n.tr("Restored workspace")
                        : OrbitL10n.fmt("Restored %@", title)
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }
}

// MARK: - Conversation Rows

@MainActor
private struct FleetDrawerConversationRow: View, Equatable {
    let store: OrbitIosStore
    let row: OrbitSidebarConversationRow
    let section: OrbitSidebarDisplayRow.Section
    let isIndented: Bool
    let hasMultipleHosts: Bool
    let isCompactOverlay: Bool

    @Environment(\.orbitPalette) private var palette

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.section == rhs.section
            && lhs.isIndented == rhs.isIndented && lhs.hasMultipleHosts == rhs.hasMultipleHosts
            && lhs.isCompactOverlay == rhs.isCompactOverlay && lhs.store === rhs.store
    }

    private var softSurfaceFill: Color {
        palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055)
    }

    private var selectedRowFill: Color {
        palette.isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.06)
    }

    var body: some View {
        if section == .attention {
            attentionRow
        } else {
            sessionRow
        }
    }

    private var attentionRow: some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent

        return Button {
            OrbitHaptics.trigger(.selection)
            store.selectAgent(hostId: hostId, agentId: agent.agentId)
            store.markAgentReadOnCore(hostId: hostId, agentId: agent.agentId)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                if agent.parentAgentId != nil {
                    OrbitSubagentAvatarView(
                        seed: agent.agentId,
                        size: 22,
                        statusDotColor: palette.warning
                    )
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .frame(width: 16, height: 16)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.title.isEmpty ? OrbitL10n.tr("New Conversation") : agent.title)
                            .font(OrbitTypography.rowTitle(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if hasMultipleHosts,
                           let hostName = row.hostDisplayName,
                           !hostName.isEmpty {
                            Text(hostName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(softSurfaceFill, in: Capsule())
                                .lineLimit(1)
                        }

                        Spacer(minLength: OrbitSpacing.xs)

                        if !row.rightLabel.isEmpty {
                            Text(row.rightLabel)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted.opacity(0.75))
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }

                    OrbitAgentMetaLineView(
                        provider: agent.provider,
                        modelLabel: row.modelLabel,
                        effortLabel: row.effortLabel,
                        fallbackLabel: OrbitFormatters.agentFallbackProviderLabel(for: agent),
                        statusText: row.statusBadge?.label ?? OrbitL10n.tr("Approval required"),
                        statusColor: palette.warning,
                        statusEmphasis: true,
                        secondaryMeta: row.projectName
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(row.isSelected ? selectedRowFill : palette.warning.opacity(palette.isDark ? 0.08 : 0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var sessionRow: some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        let isSelected = row.isSelected
        let isPinned = row.isPinned
        let isUnread = row.isUnread
        let isHighlighted = isSelected || isUnread
        let titleWeight: Font.Weight = isHighlighted ? .semibold : .medium
        let titleColor = isHighlighted ? palette.fgPrimary : palette.fgPrimary.opacity(0.80)
        let statusBadge = row.statusBadge
        let isCrewOrSubagent = isIndented || agent.parentAgentId != nil

        return Button {
            OrbitHaptics.trigger(.selection)
            store.selectAgent(hostId: hostId, agentId: agent.agentId)
            store.markAgentReadOnCore(hostId: hostId, agentId: agent.agentId)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                if isCrewOrSubagent {
                    OrbitSubagentAvatarView(
                        seed: agent.agentId,
                        size: 22,
                        statusDotColor: avatarStatusDotColor
                    )
                } else {
                    sessionStatusGutter(agent: agent, isUnread: isUnread, isWorktree: row.conversation.isWorktree)
                        .frame(width: 16, height: 16)
                }

                VStack(alignment: .leading, spacing: 2) {
                    // Line 1: 14pt Medium single-line title + optional compact trailing elapsed/stat meta
                    HStack(spacing: 6) {
                        Text(agent.title.isEmpty ? OrbitL10n.tr("New Conversation") : agent.title)
                            .font(OrbitTypography.rowTitle(titleWeight))
                            .foregroundStyle(titleColor)
                            .lineLimit(1)

                        if let handleTag = row.semanticHandle {
                            Text(handleTag)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.accentViolet)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(palette.accentViolet.opacity(0.12), in: Capsule())
                                .lineLimit(1)
                                .fixedSize()
                        }

                        if hasMultipleHosts, section == .pinned || section == .searchConversations,
                           let hostName = row.hostDisplayName,
                           !hostName.isEmpty {
                            Text(hostName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(softSurfaceFill, in: Capsule())
                                .lineLimit(1)
                                .fixedSize()
                        }

                        Spacer(minLength: OrbitSpacing.xs)

                        if !row.rightLabel.isEmpty {
                            Text(row.rightLabel)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted.opacity(0.75))
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }

                    // Line 2: 12pt [OrbitProviderIcon 11pt][Model][Effort] + optional · [Status]
                    OrbitAgentMetaLineView(
                        provider: agent.provider,
                        modelLabel: row.modelLabel,
                        effortLabel: row.effortLabel,
                        fallbackLabel: OrbitFormatters.agentFallbackProviderLabel(for: agent),
                        statusText: statusBadge?.label,
                        statusColor: statusBadge.map {
                            $0.isDanger ? palette.danger : ($0.isWarning ? palette.warning : palette.fgMuted)
                        },
                        statusEmphasis: statusBadge?.isWarning == true || statusBadge?.isDanger == true,
                        secondaryMeta: section == .searchConversations ? row.projectName : nil
                    )
                }
            }
            .padding(.leading, isIndented ? 18 : 8)
            .padding(.trailing, 8)
            .padding(.vertical, 5)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? selectedRowFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("orbit.drawer.agent.\(agent.agentId)")
        .contextMenu {
            if !hostId.isEmpty {
                Button {
                    store.renameTarget = .agent(
                        hostId: hostId,
                        agentId: agent.agentId,
                        currentTitle: agent.title,
                        currentHandle: agent.handle
                    )
                } label: {
                    Label("Rename", systemImage: "pencil")
                }

                Button {
                    store.organizeProjectWorkspaces(
                        projectRoot: row.effectiveProjectRoot,
                        agentIds: [agent.agentId],
                        autoApply: true,
                        hostId: hostId
                    )
                } label: {
                    Label("AI Classify Session", systemImage: "sparkles")
                }

                Button {
                    store.summarizeAgent(agent.agentId, hostId: hostId)
                } label: {
                    Label("AI Update Summary", systemImage: "text.badge.star")
                }

                Menu {
                    ForEach((currentProject?.workspaces ?? []).filter { $0.isCurated || $0.isMultiAgent }) { ws in
                        Button {
                            store.moveAgentToWorkspace(
                                agentId: agent.agentId,
                                targetWorkspaceId: ws.workspaceId,
                                hostId: hostId
                            )
                        } label: {
                            Label(
                                ws.title,
                                systemImage: ws.workspaceId == agent.workspaceId ? "checkmark" : "square.stack.3d.up"
                            )
                        }
                    }
                    Button {
                        if isCompactOverlay { store.isDrawerOpen = false }
                        store.activeSheet = .createWorkspace(
                            hostId: hostId,
                            projectRoot: row.effectiveProjectRoot,
                            projectName: row.projectName,
                            isGitRepo: currentProject?.isGitRepo ?? false,
                            moveAgentId: agent.agentId
                        )
                    } label: {
                        Label("New Workspace…", systemImage: "plus.rectangle.on.folder")
                    }
                    Button {
                        store.moveAgentToWorkspace(
                            agentId: agent.agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true,
                            hostId: hostId
                        )
                    } label: {
                        Label("Move to Unassigned", systemImage: "tray")
                    }
                } label: {
                    Label("Move to Workspace", systemImage: "folder.badge.gearshape")
                }

                Divider()

                Button {
                    store.togglePinThread(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin")
                }

                if isUnread {
                    Button {
                        store.markAgentRead(hostId: hostId, agentId: agent.agentId)
                    } label: {
                        Label("Mark Read", systemImage: "envelope.open")
                    }
                } else if !isSelected {
                    Button {
                        store.markAgentUnread(hostId: hostId, agentId: agent.agentId)
                    } label: {
                        Label("Mark Unread", systemImage: "envelope.badge")
                    }
                }
            }

            Button {
                store.startNewSessionDraft(cwd: agent.cwd, provider: agent.provider, hostId: hostId)
            } label: {
                Label("New Conversation Here", systemImage: "square.and.pencil")
            }

            Button {
                store.openTerminal(inCwd: agent.cwd, hostId: hostId)
            } label: {
                Label("Terminal", systemImage: "terminal")
            }

            Button {
                store.copyThreadTranscript(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label("Copy Transcript", systemImage: "doc.on.doc")
            }

            Button {
                store.copyPathToClipboard(agent.cwd)
            } label: {
                Label("Copy Path", systemImage: "square.on.square")
            }

            Button {
                UIPasteboard.general.string = agent.agentId
                store.hapticLight()
                store.showToast("Copied thread ID")
            } label: {
                Label("Copy Thread ID", systemImage: "number")
            }

            if !agent.workspaceId.isEmpty || agent.parentAgentId != nil {
                Button {
                    store.detachAgent(agent.agentId, hostId: hostId)
                } label: {
                    Label("Detach Session", systemImage: "arrow.up.right.square")
                }
            }

            Divider()

            Button(role: .destructive) {
                store.archiveSession(agent.agentId, hostId: hostId)
            } label: {
                Label {
                    Text("Archive")
                } icon: {
                    Image(systemName: "archivebox")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color(uiColor: .systemRed), Color(uiColor: .systemRed))
                }
            }
            .tint(nil)

            Button(role: .destructive) {
                store.deleteAgentPermanently(agent.agentId, hostId: hostId)
            } label: {
                Label("Delete Permanently", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                store.togglePinThread(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin")
            }
            .tint(palette.primary)

            if isUnread {
                Button {
                    store.markAgentRead(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label("Mark Read", systemImage: "envelope.open")
                }
                .tint(palette.accentSky)
            } else if !isSelected {
                Button {
                    store.markAgentUnread(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label("Mark Unread", systemImage: "envelope.badge")
                }
                .tint(palette.accentSky)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                store.archiveSession(agent.agentId, hostId: hostId)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
        }
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var currentProject: FfiSidebarProjectGroup? {
        guard let projectId = row.projectId else { return nil }
        return store.sidebarState.projectsById[projectId]
    }

    private var avatarStatusDotColor: Color? {
        switch row.avatarStatusDot {
        case .warning: return palette.warning
        case .danger: return palette.danger
        case .running: return palette.direct
        case .unread: return palette.accentSky
        case nil: return nil
        }
    }

    @ViewBuilder
    private func sessionStatusGutter(agent: FfiAgentCard, isUnread: Bool, isWorktree: Bool) -> some View {
        // Strict status gutter priority: Awaiting Permission > Error > Foreground/Async Running (spinner) > Manual Unread > Armed Timer > Unread > Worktree
        if agent.isAwaitingPermission {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.warning)
        } else if agent.statusLabel == "Error" {
            Circle()
                .fill(palette.danger)
                .frame(width: 7, height: 7)
        } else if agent.isForegroundRunning || agent.isAsyncWorkRunning {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 12.5)
        } else if isUnread && agent.attentionLabel == "manual_unread" {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 7, height: 7)
        } else if agent.isTimerWaiting {
            Image(systemName: "alarm")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted.opacity(0.8))
        } else if isUnread {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 7, height: 7)
        } else if isWorktree {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted.opacity(0.65))
        } else {
            Color.clear
        }
    }

}

// Wave 1's row projection deliberately excludes drawer navigation and badge state.
@MainActor
private final class FleetDrawerChrome: ObservableObject {
    struct Snapshot: Equatable {
        struct Host: Equatable {
            let displayName: String
            let connectionState: FfiConnectionState
        }

        let hostCount: Int
        let firstHostId: String?
        let hostsById: [String: Host]
        let fleetHealth: OrbitFleetHealthSummary
        let selectedHostId: String?
        let draftCwd: String?
        let hasLocalDaemon: Bool
        let hasOutdatedHosts: Bool
        let isPersonalAgentSelected: Bool
        let isShowingGlobalOverview: Bool
        let isAutomationsSelected: Bool
        let hasRouterAgent: Bool
        let pendingApprovals: Int
        let activeScheduleCount: Int
        let archivedCount: Int
        let sort: OrbitSidebarProjectSort
        let filter: OrbitSidebarThreadFilter

        @MainActor init(store: OrbitIosStore) {
            hostCount = store.hosts.count
            firstHostId = store.hosts.first?.hostId
            hostsById = Dictionary(store.hosts.map { host in
                (host.hostId, Host(displayName: host.displayName, connectionState: host.connectionState))
            }, uniquingKeysWith: { first, _ in first })
            fleetHealth = OrbitFleetHealthLogic.summarize(phases: store.hosts.map { host in
                switch host.connectionState {
                case .onlineDirect: return .onlineDirect
                case .onlineRelay: return .onlineRelay
                case .connectingDirect: return .connectingDirect
                case .connectingRelay: return .connectingRelay
                case .disconnected: return .disconnected
                }
            })
            selectedHostId = store.selectedHostId
            draftCwd = store.isDraftNewSession ? store.activeCwd : nil
            hasLocalDaemon = store.localDaemonUri != nil
            hasOutdatedHosts = !store.outdatedOnlineHosts.isEmpty
            isPersonalAgentSelected = store.isActiveAgentPersonalAgent
            isShowingGlobalOverview = store.isShowingGlobalOverview
            isAutomationsSelected = store.activeSheet == .automations
            hasRouterAgent = store.routerHostCandidates.contains { $0.routerEnabled && $0.activeRouterAgentId != nil }
            pendingApprovals = Int(store.totalPendingApprovals)
            activeScheduleCount = store.hosts.reduce(0) { total, host in
                total + (store.detail(forHostId: host.hostId)?.schedules.filter { $0.status == .active }.count ?? 0)
            }
            archivedCount = store.archivedAgentsCount
            sort = store.sidebarProjectSort
            filter = store.sidebarThreadFilter
        }
    }

    @Published private(set) var state: Snapshot
    private var subscription: AnyCancellable?

    init(store: OrbitIosStore) {
        state = Snapshot(store: store)
        func changes<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never> where P.Failure == Never {
            publisher.dropFirst().map { _ in () }.eraseToAnyPublisher()
        }

        subscription = Publishers.MergeMany([
            changes(store.$hosts),
            changes(store.$selectedHostId),
            changes(store.$selectedAgentId),
            changes(store.$activeCwd),
            changes(store.$localDaemonUri),
            changes(store.$isShowingGlobalOverview),
            changes(store.$activeSheet),
            changes(store.$routerHostCandidates),
            changes(store.$totalPendingApprovals),
            changes(store.$hostDetailsByHostId),
            changes(store.$currentHostDetail),
            changes(store.$sidebarProjectSort),
            changes(store.$sidebarThreadFilter),
            changes(store.stageState.$agentStage.map { $0?.agent?.isPersonalRouter }.removeDuplicates())
        ])
        // Published values arrive before the store's setters finish. Read once after the update.
        .debounce(for: .zero, scheduler: RunLoop.main)
        .sink { [weak self, weak store] in
            guard let self, let store else { return }
            let next = Snapshot(store: store)
            if state != next { state = next }
        }
    }
}

struct OrbitHostPickerPopover: View {
    @ObservedObject var store: OrbitIosStore
    let showPairingActions: Bool
    let onSelectHost: (String) -> Void
    var onPairNewHost: (() -> Void)? = nil
    var onConnectLocalHost: (() -> Void)? = nil
    var title: String = OrbitL10n.tr("Hosts")

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let hostCount = max(1, store.hosts.count)
        let listHeight = min(CGFloat(hostCount) * 48 + 8, 220)
        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: title)
                .padding(.horizontal, 10)

            ScrollView(.vertical, showsIndicators: true) {
                hostRowsStack
            }
            .frame(height: listHeight)

            if showPairingActions {
                OrbitHairline()
                    .padding(.horizontal, 20)
                    .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 2) {
                    OrbitPopoverActionRow(
                        title: OrbitL10n.tr("Pair New Host"),
                        systemImage: "qrcode.viewfinder"
                    ) {
                        onPairNewHost?()
                    }

                    if store.localDaemonUri != nil {
                        OrbitPopoverActionRow(
                            title: OrbitL10n.tr("Connect Local Host"),
                            systemImage: "bolt.horizontal.circle"
                        ) {
                            onConnectLocalHost?()
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .padding(.vertical, 10)
        .frame(width: 268)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var duplicateDisplayNames: Set<String> {
        var counts: [String: Int] = [:]
        for h in store.hosts { counts[h.displayName, default: 0] += 1 }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    private var hostRowsStack: some View {
        let dupNames = duplicateDisplayNames
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(store.hosts, id: \.hostId) { h in
                let route = OrbitFormatters.compactTopBarConnectionLabel(for: h)
                let baseDetail = h.lastPingMs.map { "\(route) · \($0)ms" } ?? route
                let disambig = dupNames.contains(h.displayName)
                    ? OrbitEndpointLogic.disambiguationSuffix(
                        hostId: h.hostId,
                        remotePort: h.remoteDaemonPort,
                        directEndpoints: h.directEndpoints
                    )
                    : ""
                let detail = disambig.isEmpty ? baseDetail : "\(baseDetail) · \(disambig)"
                let isSelected = h.hostId == store.selectedHostId

                OrbitPopoverOptionRow(
                    title: h.displayName,
                    subtitle: detail,
                    isSelected: isSelected,
                    action: {
                        onSelectHost(h.hostId)
                    },
                    leading: {
                        Circle()
                            .fill(palette.connectionColor(h.connectionState))
                            .frame(width: 7, height: 7)
                            .frame(width: 16, alignment: .center)
                    },
                    trailingBadge: {
                        if h.pendingApprovalCount > 0 {
                            Text("\(h.pendingApprovalCount)")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(palette.warning.opacity(0.16), in: Capsule())
                        }
                    }
                )
            }
        }
        .padding(.horizontal, 10)
    }
}
