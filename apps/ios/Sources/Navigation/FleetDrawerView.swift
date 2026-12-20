import Combine
import SwiftUI
import UIKit

private enum DrawerLayout {
    static let chromeHorizontalPadding: CGFloat = OrbitSpacing.lg
    static let rowOuterInset: CGFloat = 10
    static let rowInnerLeading: CGFloat = 10
    static let rowInnerTrailing: CGFloat = 18
    static let iconColumnWidth: CGFloat = 20
    static let iconTitleSpacing: CGFloat = 10
    static let rowCornerRadius: CGFloat = 11
    static let singleLineMinHeight: CGFloat = 40
    static let projectHeaderMinHeight: CGFloat = 36
    static let sectionHeaderMinHeight: CGFloat = 32
    static let trailingActionButtonWidth: CGFloat = OrbitSpacing.hitTarget
    static let trailingActionOuterOffset: CGFloat = 4
    static let headerTrailingActionPadding: CGFloat = 14
    static let workspaceIndent: CGFloat = 14
    static let workspaceChildIndent: CGFloat = 14

    static func selectedRowFill(for palette: OrbitPalette) -> Color {
        palette.isDark
            ? Color.white.opacity(0.105)
            : Color(hex: "#14161D").opacity(0.068)
    }

    static func softSurfaceFill(for palette: OrbitPalette) -> Color {
        palette.isDark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.055)
    }
}

private enum DrawerTypography {
    static func navTitle(_ weight: Font.Weight = .regular) -> Font {
        .system(.subheadline, design: .default, weight: weight)
    }

    static func sectionHeader() -> Font {
        .system(.footnote, design: .default, weight: .semibold)
    }

    static func projectTitle(_ weight: Font.Weight = .medium) -> Font {
        .system(.subheadline, design: .default, weight: weight)
    }

    static func rowTitle(_ weight: Font.Weight = .regular) -> Font {
        .system(.subheadline, design: .default, weight: weight)
    }

    static func meta(_ weight: Font.Weight = .regular) -> Font {
        .system(.caption, design: .default, weight: weight).monospacedDigit()
    }

    static func badge(_ weight: Font.Weight = .medium) -> Font {
        .system(.caption2, design: .default, weight: weight)
    }
}

@MainActor
struct FleetDrawerView: View, Equatable {
    let store: OrbitIosStore
    let isCompactOverlay: Bool

    @ObservedObject private var sidebarState: OrbitSidebarState
    @StateObject private var chrome: FleetDrawerChrome

    private struct ArchiveWorkspaceRequest: Equatable {
        let hostId: String
        let workspaceId: String
        let title: String
        let keepUnclassified: Bool
        var isEmptyDelete: Bool = false
    }

    private struct MergeWorkspaceRequest: Equatable {
        let hostId: String
        let sourceWorkspaceId: String
        let sourceTitle: String
        let targetWorkspaceId: String
        let targetTitle: String
        let threadCount: Int
    }

    private struct DeleteAgentRequest: Equatable {
        let hostId: String
        let agentId: String
        let title: String
        let provider: FfiProviderKind
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isSearchFocused: Bool
    @State private var confirmArchiveWorkspace: ArchiveWorkspaceRequest? = nil
    @State private var confirmMergeWorkspace: MergeWorkspaceRequest? = nil
    @State private var confirmDeleteAgent: DeleteAgentRequest? = nil
    @State private var confirmRemoveProject: FfiSidebarProjectGroup? = nil
    @State private var pendingFooterTask: Task<Void, Never>? = nil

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

    private var softSurfaceFill: Color {
        DrawerLayout.softSurfaceFill(for: palette)
    }

    private var selectedRowFill: Color {
        DrawerLayout.selectedRowFill(for: palette)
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
        .onDisappear {
            pendingFooterTask?.cancel()
            pendingFooterTask = nil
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

    // MARK: - Top Global Nav Rows (Scroll inline with canvas for seamless Liquid Glass edge fade)

    @ViewBuilder
    private var globalNavRows: some View {
        let isPersonalAgentSelected = !chrome.state.isShowingGlobalOverview && chrome.state.isPersonalAgentSelected
        let isAutomationsSelected = chrome.state.isAutomationsSelected
        let pendingCount = chrome.state.personalAgentNeedsYouCount
        let activeScheduleCount = chrome.state.activeScheduleCount

        // 1. Automations
        Button {
            OrbitHaptics.trigger(.selection)
            if isCompactOverlay {
                OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                    store.isDrawerOpen = false
                }
            }
            store.presentSheetSafely(.automations)
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(isAutomationsSelected ? palette.fgPrimary : palette.fgSecondary)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Automations"))
                    .font(DrawerTypography.navTitle(isAutomationsSelected ? .semibold : .regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if activeScheduleCount > 0 {
                    Text("\(activeScheduleCount)")
                        .font(DrawerTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: isAutomationsSelected, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityLabel(OrbitL10n.tr("Automations"))
        .accessibilityValue(
            activeScheduleCount > 0
                ? OrbitL10n.fmt("%d active schedules", activeScheduleCount)
                : ""
        )
        .accessibilityAddTraits(isAutomationsSelected ? .isSelected : [])
        .listRowInsets(EdgeInsets(top: 6, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)

        // 2. Personal Agent
        Button {
            OrbitHaptics.trigger(.selection)
            store.openPersonalAgentOrOverview()
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(isPersonalAgentSelected ? palette.fgPrimary : palette.fgSecondary)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Personal Agent"))
                    .font(DrawerTypography.navTitle(isPersonalAgentSelected ? .semibold : .regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(DrawerTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: isPersonalAgentSelected, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityLabel(OrbitL10n.tr("Personal Agent"))
        .accessibilityValue(
            pendingCount > 0
                ? OrbitL10n.fmt("%d pending approvals", pendingCount)
                : ""
        )
        .accessibilityAddTraits(isPersonalAgentSelected ? .isSelected : [])
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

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
                        pendingFooterTask?.cancel()
                        pendingFooterTask = nil
                        OrbitHaptics.trigger(.selection)
                        if isCompactOverlay {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                                store.isDrawerOpen = false
                            }
                        }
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
                    if isCompactOverlay {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                            store.isDrawerOpen = false
                        }
                    }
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
                                if isCompactOverlay {
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                                        store.isDrawerOpen = false
                                    }
                                }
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

    private var topHeaderVeil: some View {
        LinearGradient(
            stops: [
                .init(color: palette.drawer.opacity(0.96), location: 0.0),
                .init(color: palette.drawer.opacity(0.82), location: 0.48),
                .init(color: palette.drawer.opacity(0.36), location: 0.80),
                .init(color: palette.drawer.opacity(0.0), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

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
                        prompt: Text(OrbitL10n.tr("Search")).foregroundColor(palette.fgMuted.opacity(0.68))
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

    private var unpairedTopHeader: some View {
        HStack {
            Text(OrbitL10n.tr("Orbit"))
                .font(OrbitTypography.title)
                .foregroundStyle(palette.fgPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
        .frame(height: OrbitSpacing.topBarHeight)
        .padding(.horizontal, DrawerLayout.chromeHorizontalPadding)
        .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
        .background {
            topHeaderVeil
                .ignoresSafeArea(edges: .top)
        }
    }

    private func triggerGlobalSearchFromDrawer() {
        OrbitHaptics.trigger(.light)
        let q = trimmedSearchQuery
        isSearchFocused = false
        if isCompactOverlay {
            OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                store.isDrawerOpen = false
            }
        }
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
        let rows = sidebarState.rows.filter(isRenderableRow)
        let showingSearch = isShowingSearchResults
        return List {
            if showingSearch {
                ForEach(rows) { row in
                    displayRow(row, hasAttention: false)
                }
            } else {
                let preProjectRows = rows.filter { $0.section == .attention || $0.section == .pinned }
                let projectRows = rows.filter { $0.section == .projects }
                let hasAttention = preProjectRows.contains { $0.section == .attention }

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
    private var unpairedDrawerContent: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            Text(
                chrome.state.hasLocalDaemon
                    ? OrbitL10n.tr("Local Orbit daemon detected on this Mac.")
                    : OrbitL10n.tr("Pair your workstation or Linux devbox to inspect projects and live conversations.")
            )
            .font(OrbitTypography.subhead(.regular))
            .foregroundStyle(palette.fgSecondary)

            if chrome.state.hasLocalDaemon {
                Button {
                    OrbitHaptics.trigger(.selection)
                    _ = store.connectLocalSimulatorHost()
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                            .font(OrbitTypography.iconSmall)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Connect Local Host"))
                            .font(OrbitTypography.subhead(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(height: OrbitSpacing.chromeCircleSize)
                    .background(palette.primary, in: Capsule())
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            }
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, OrbitSpacing.lg)
        .listRowInsets(EdgeInsets(top: 6, leading: DrawerLayout.rowOuterInset, bottom: 4, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var activeUnreadFilterBannerRow: some View {
        HStack(spacing: OrbitSpacing.xs) {
            Text(OrbitL10n.tr("Showing active & unread"))
                .font(DrawerTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                OrbitHaptics.trigger(.light)
                store.sidebarThreadFilter = .all
            } label: {
                Text(OrbitL10n.tr("Reset"))
                    .font(DrawerTypography.meta(.semibold))
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, 2)
        .listRowInsets(EdgeInsets(top: 0, leading: DrawerLayout.rowOuterInset, bottom: 4, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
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

    @ViewBuilder
    private func conversationLeadingSwipeActions(row: OrbitSidebarConversationRow) -> some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        let isPinned = row.isPinned
        let isUnread = row.isUnread
        let isSelected = row.isSelected
        // UIKit swipe action labels render white over tint; avoid near-white palette.primary in dark mode.
        let pinTint = palette.isDark ? Color(hex: "#4A5060") : palette.primary
        let unreadTint = palette.isDark ? Color(hex: "#2563EB") : palette.accentSky

        if !hostId.isEmpty {
            Button {
                store.togglePinThread(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label(
                    OrbitL10n.tr(isPinned ? "Unpin" : "Pin"),
                    systemImage: isPinned ? "pin.slash" : "pin"
                )
            }
            .tint(pinTint)

            if isUnread {
                Button {
                    store.markAgentRead(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Mark Read"), systemImage: "checkmark.bubble")
                }
                .tint(unreadTint)
            } else if !isSelected {
                Button {
                    store.markAgentUnread(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Mark Unread"), systemImage: "circle.inset.filled")
                }
                .tint(unreadTint)
            }
        }
    }

    @ViewBuilder
    private func conversationTrailingSwipeActions(row: OrbitSidebarConversationRow) -> some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        if !agent.isPersonalRouter {
            Button {
                OrbitHaptics.trigger(.selection)
                store.archiveSession(agent.agentId, hostId: hostId)
            } label: {
                Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
            }
            .tint(Color(hex: palette.isDark ? "#3A3E4D" : "#5F6477"))
        }
    }

    private var searchGlobalButton: some View {
        Button {
            triggerGlobalSearchFromDrawer()
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Search across all hosts"))
                    .font(DrawerTypography.rowTitle(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 8)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            OrbitSidebarRowButtonStyle(
                isSelected: false,
                restingFill: palette.elevated,
                strokeColor: palette.hairline
            )
        )
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 6, leading: DrawerLayout.rowOuterInset, bottom: 6, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func searchEmptyState(query: String) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(OrbitL10n.fmt("No matches for \"%@\"", query))
                .font(DrawerTypography.rowTitle(.regular))
                .foregroundStyle(palette.fgMuted)

            Button {
                OrbitHaptics.trigger(.light)
                store.drawerSearchQuery = ""
            } label: {
                Text(OrbitL10n.tr("Clear search"))
                    .font(DrawerTypography.meta(.medium))
                    .foregroundStyle(palette.primary)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, OrbitSpacing.md)
        .listRowInsets(EdgeInsets(top: 2, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func searchProjectRow(
        hostId: String, name: String, cwd: String, branch: String?, hostDisplayName: String?
    ) -> some View {
        let resolvedHost = chrome.state.hostsById[hostId]
        let compactHost: String? = {
            guard chrome.state.hostCount > 1 else { return nil }
            if let label = resolvedHost?.compactLabel, !label.isEmpty { return label }
            if let fallback = hostDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
                return OrbitFormatters.compactHostLabel(hostId: hostId, displayName: fallback, in: store.hosts)
            }
            return nil
        }()
        return Button {
            OrbitHaptics.trigger(.selection)
            store.startNewSessionDraft(cwd: cwd, hostId: hostId)
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                OrbitProjectTitleHostLayout(spacing: 6) {
                    Text(name)
                        .font(DrawerTypography.rowTitle(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let compactHost {
                        HStack(spacing: 4) {
                            if let state = resolvedHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 5.5, height: 5.5)
                                    .accessibilityHidden(true)
                            }
                            Text(compactHost)
                                .font(DrawerTypography.badge())
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(softSurfaceFill, in: Capsule())
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: OrbitSpacing.xs)

                if let br = branch, !br.isEmpty {
                    Text(br)
                        .font(DrawerTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 84, alignment: .trailing)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func emptyProjectBanner(isFiltered: Bool) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(
                isFiltered
                    ? OrbitL10n.tr("No active or unread conversations")
                    : OrbitL10n.tr("No projects yet")
            )
            .font(DrawerTypography.rowTitle(.regular))
            .foregroundStyle(palette.fgMuted)

            if isFiltered {
                Button {
                    OrbitHaptics.trigger(.light)
                    store.sidebarThreadFilter = .all
                } label: {
                    Text(OrbitL10n.tr("Show all conversations"))
                        .font(DrawerTypography.meta(.medium))
                        .foregroundStyle(palette.primary)
                        .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            }
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, OrbitSpacing.sm)
        .listRowInsets(EdgeInsets(top: 2, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func organizingProgressRow(status: FfiWorkspaceOrganizeStatus) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 11, lineWidth: 1.35)
            Text(status.message.isEmpty ? OrbitL10n.tr("AI organizing workspaces…") : status.message)
                .font(DrawerTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceIndent)
        .padding(.trailing, DrawerLayout.rowInnerTrailing)
        .padding(.vertical, 6)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func workspaceHeaderRow(
        workspace: FfiSidebarWorkspaceGroup,
        project: FfiSidebarProjectGroup,
        isCollapsed: Bool
    ) -> some View {
        let extraDirs = project.directories.dropFirst()
        let status = sidebarState.workspaceStatusByKey[
            OrbitSidebarProjectionBuilder.workspaceKey(projectId: project.id, workspaceId: workspace.workspaceId)
        ]
        let memberCount = max(status?.activeThreadCount ?? 0, Int(workspace.peerCount))
        let hasThreads = memberCount > 0
        let hasActiveMember = status?.hasActiveMember == true
        let soleSubtitle = (isCollapsed && memberCount == 1)
            ? OrbitWorkspaceNavigationLogic.soleMemberSubtitle(
                workspaceTitle: workspace.title,
                soleMemberTitle: status?.soleMemberTitle
            )
            : nil
        let awaitingCount = status?.awaitingCount ?? 0
        let errorCount = status?.errorCount ?? 0
        let runningCount = status?.runningCount ?? 0
        let unreadCount = status?.unreadCount ?? 0
        let timerCount = status?.timerCount ?? 0
        let workspaceStatusA11y: String = {
            if workspace.hasConflict {
                return OrbitL10n.tr("Conflict warning")
            }
            if awaitingCount > 0 {
                return OrbitL10n.tr("Approval required")
            }
            if errorCount > 0 {
                return OrbitL10n.tr("Error")
            }
            if runningCount > 0 {
                return OrbitL10n.tr("Working")
            }
            if unreadCount > 0 {
                return OrbitL10n.tr("Unread")
            }
            if timerCount > 0 {
                return OrbitL10n.tr("Timer waiting")
            }
            return ""
        }()

        return HStack(spacing: 2) {
            // Desktop `#182` parity: tapping curated workspace row opens its active/last-visited session.
            Button {
                OrbitHaptics.trigger(.selection)
                store.openWorkspacePrimarySession(hostId: project.hostId, workspaceId: workspace.workspaceId)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: workspace.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(hasActiveMember ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 18, height: 18, alignment: .center)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(workspace.title)
                            .font(.system(.footnote, design: .default, weight: hasActiveMember ? .semibold : .medium))
                            .foregroundStyle(hasActiveMember ? palette.fgPrimary : palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let soleSubtitle {
                            Text(soleSubtitle)
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 2)
                }
                .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceIndent)
                .padding(.vertical, soleSubtitle == nil ? 6 : 5)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(
                OrbitSidebarRowButtonStyle(
                    isSelected: isCollapsed && hasActiveMember,
                    selectedFill: selectedRowFill
                )
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(workspace.title)
            .accessibilityValue(
                workspaceStatusA11y.isEmpty
                    ? OrbitL10n.fmt("%d sessions", memberCount)
                    : "\(OrbitL10n.fmt("%d sessions", memberCount)), \(workspaceStatusA11y)"
            )

            // Priority signal cluster: Conflict > Approval > Error > Running > Unread > Timer (C10)
            if workspace.hasConflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            } else if awaitingCount > 0 {
                HStack(spacing: 3) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)
                    if awaitingCount > 1 {
                        Text("\(awaitingCount)")
                            .font(DrawerTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                    }
                }
                .padding(.trailing, 3)
                .accessibilityHidden(true)
            } else if errorCount > 0 {
                Circle()
                    .fill(palette.danger)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            } else if runningCount > 0 {
                HStack(spacing: 3) {
                    OrbitSpinnerRingView(color: palette.fgSecondary, size: 10.5, lineWidth: 1.3)
                    if runningCount > 1 {
                        Text("\(runningCount)")
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .padding(.trailing, 3)
                .accessibilityHidden(true)
            } else if unreadCount > 0 {
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 5.5, height: 5.5)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            } else if timerCount > 0 {
                Image(systemName: "alarm")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            }

            // Trailing `N ▾` Directory trigger (when populated) or `+` New Session (when empty)
            if hasThreads {
                Button {
                    OrbitHaptics.trigger(.selection)
                    if isCompactOverlay {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                            store.isDrawerOpen = false
                        }
                    }
                    store.presentSheetSafely(
                        .workspaceSessionDirectory(hostId: project.hostId, workspaceId: workspace.workspaceId)
                    )
                } label: {
                    HStack(spacing: 3) {
                        Text("\(memberCount)")
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(softSurfaceFill, in: Capsule())
                    .frame(minWidth: DrawerLayout.trailingActionButtonWidth, minHeight: DrawerLayout.projectHeaderMinHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
                .accessibilityLabel(OrbitL10n.fmt("Open %@ directory (%d sessions)", workspace.title, memberCount))
            } else {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.startNewSessionDraft(
                        cwd: workspace.cwd,
                        extraDirs: Array(extraDirs),
                        workspaceId: workspace.workspaceId,
                        hostId: project.hostId
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .hoverEffect(.highlight)
                        .frame(width: DrawerLayout.trailingActionButtonWidth, height: DrawerLayout.projectHeaderMinHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
                .accessibilityLabel(OrbitL10n.fmt("New Session in %@", workspace.title))
            }
        }
        .padding(.trailing, DrawerLayout.trailingActionOuterOffset)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            Section {
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        store.toggleWorkspaceCollapsed(workspace.workspaceId)
                    }
                } label: {
                    Label(
                        isCollapsed ? OrbitL10n.tr("Expand Inline") : OrbitL10n.tr("Collapse Inline"),
                        systemImage: isCollapsed ? "chevron.down.circle" : "chevron.up.circle"
                    )
                }

                Button {
                    store.startNewSessionDraft(
                        cwd: workspace.cwd,
                        extraDirs: Array(extraDirs),
                        workspaceId: workspace.workspaceId,
                        hostId: project.hostId
                    )
                } label: {
                    Label(OrbitL10n.tr("New Conversation in Workspace"), systemImage: "square.and.pencil")
                }

                Button {
                    if isCompactOverlay { store.isDrawerOpen = false }
                    store.openWorkspaceBoard(workspaceId: workspace.workspaceId, hostId: project.hostId)
                } label: {
                    Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                }

                Button {
                    if isCompactOverlay { store.isDrawerOpen = false }
                    store.presentSheetSafely(.spawnPeer(workspaceId: workspace.workspaceId, hostId: project.hostId))
                } label: {
                    Label(OrbitL10n.tr("Add Workspace Peer"), systemImage: "person.badge.plus")
                }

                if workspace.isWorktree || project.isGitRepo {
                    Button {
                        if isCompactOverlay { store.isDrawerOpen = false }
                        store.presentSheetSafely(.worktreeHandoff(hostId: project.hostId, workspaceId: workspace.workspaceId))
                    } label: {
                        Label(OrbitL10n.tr("Worktree Handoff"), systemImage: "arrow.triangle.branch")
                    }
                }

                if !project.hostId.isEmpty {
                    Button {
                        store.renameTarget = .workspace(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            currentTitle: workspace.title
                        )
                    } label: {
                        Label(OrbitL10n.tr("Rename Workspace"), systemImage: "pencil")
                    }
                }

                let otherWorkspaces = (sidebarState.curatedActiveWorkspacesByProjectId[project.id] ?? [])
                    .filter { $0.workspaceId != workspace.workspaceId }
                if !otherWorkspaces.isEmpty {
                    Menu {
                        ForEach(otherWorkspaces) { target in
                            Button(target.title) {
                                confirmMergeWorkspace = MergeWorkspaceRequest(
                                    hostId: project.hostId,
                                    sourceWorkspaceId: workspace.workspaceId,
                                    sourceTitle: workspace.title,
                                    targetWorkspaceId: target.workspaceId,
                                    targetTitle: target.title,
                                    threadCount: memberCount
                                )
                            }
                        }
                    } label: {
                        Label(OrbitL10n.tr("Merge Into…"), systemImage: "arrow.triangle.merge")
                    }
                }
            }

            Section {
                if hasThreads {
                    Button {
                        confirmArchiveWorkspace = ArchiveWorkspaceRequest(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            title: workspace.title,
                            keepUnclassified: true
                        )
                    } label: {
                        Label(OrbitL10n.tr("Dissolve (Keep Sessions)"), systemImage: "tray")
                    }

                    Button(role: .destructive) {
                        confirmArchiveWorkspace = ArchiveWorkspaceRequest(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            title: workspace.title,
                            keepUnclassified: false
                        )
                    } label: {
                        Label(OrbitL10n.tr("Archive Workspace & Sessions"), systemImage: "archivebox")
                    }
                } else {
                    Button(role: .destructive) {
                        confirmArchiveWorkspace = ArchiveWorkspaceRequest(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            title: workspace.title,
                            keepUnclassified: true,
                            isEmptyDelete: true
                        )
                    } label: {
                        Label(OrbitL10n.tr("Delete Workspace"), systemImage: "trash")
                    }
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 3, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func emptyWorkspacePlaceholderRow(
        workspace: FfiSidebarWorkspaceGroup,
        project: FfiSidebarProjectGroup
    ) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            store.startNewSessionDraft(
                cwd: workspace.cwd,
                extraDirs: Array(project.directories.dropFirst()),
                workspaceId: workspace.workspaceId,
                hostId: project.hostId
            )
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 12))
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Start first conversation"))
                    .font(DrawerTypography.meta(.regular))
                Spacer()
            }
            .foregroundStyle(palette.fgMuted)
            .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceChildIndent + DrawerLayout.iconColumnWidth + DrawerLayout.iconTitleSpacing)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 6)
            .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
        .listRowInsets(EdgeInsets(top: 0, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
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
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    store.toggleInboxCollapsed(projectId: project.id, currentlyCollapsed: isCollapsed)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 18, height: 18, alignment: .center)
                        .accessibilityHidden(true)

                    HStack(spacing: 5) {
                        Text(OrbitL10n.fmt("Unassigned (%d)", count))
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isCollapsed)
                            .accessibilityHidden(true)
                    }

                    Spacer(minLength: 2)
                }
                .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceIndent)
                .padding(.vertical, 6)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
            .accessibilityElement(children: .combine)
            .accessibilityValue(OrbitL10n.tr(isCollapsed ? "Collapsed" : "Expanded"))

            Button {
                OrbitHaptics.trigger(.selection)
                store.organizeProjectWorkspaces(
                    projectRoot: project.primaryCwd,
                    agentIds: unclassifiedIds,
                    autoApply: true,
                    hostId: project.hostId
                )
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .medium))
                        .accessibilityHidden(true)
                    Text(OrbitL10n.tr("AI Organize"))
                        .font(DrawerTypography.meta(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 6)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            .padding(.trailing, DrawerLayout.rowInnerTrailing - 6)
        }
        .listRowInsets(EdgeInsets(top: 4, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: - Section Headers & Pagination

    private func sectionHeaderRow(
        _ title: String,
        count: Int? = nil,
        accentColor: Color? = nil,
        topPadding: CGFloat = 14
    ) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Text(title)
                .font(DrawerTypography.sectionHeader())
                .foregroundStyle(accentColor ?? palette.fgMuted)

            if let count = count, count > 0 {
                Text("\(count)")
                    .font(DrawerTypography.meta(.semibold))
                    .foregroundStyle((accentColor ?? palette.fgMuted).opacity(0.85))
            }

            Spacer()
        }
        .padding(.leading, DrawerLayout.rowInnerLeading)
        .padding(.trailing, DrawerLayout.rowInnerTrailing)
        .padding(.top, topPadding)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .listRowInsets(EdgeInsets(top: 0, leading: DrawerLayout.rowOuterInset, bottom: 0, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func showMoreLessRow(projectId: String, hiddenCount: Int, isExpandedAll: Bool) -> some View {
        Button {
            OrbitHaptics.trigger(.light)
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                if isExpandedAll {
                    store.expandedMoreProjectIds.remove(projectId)
                } else {
                    store.expandedMoreProjectIds.insert(projectId)
                }
            }
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Color.clear
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth)
                    .accessibilityHidden(true)

                Text(isExpandedAll ? OrbitL10n.tr("Show less") : OrbitL10n.fmt("Show %d more…", hiddenCount))
                    .font(DrawerTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted.opacity(0.85))

                Spacer()
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 6)
            .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: - Bottom Bar: Desktop-Parity Settings + Conditional Fleet Health Pill + Archived

    private var bottomFooterVeil: some View {
        LinearGradient(
            stops: [
                .init(color: palette.drawer.opacity(0.0), location: 0.0),
                .init(color: palette.drawer.opacity(0.72), location: 0.35),
                .init(color: palette.drawer.opacity(0.94), location: 0.70),
                .init(color: palette.drawer, location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var drawerFooterBar: some View {
        let health = chrome.state.fleetHealth
        let healthA11yValue: String = {
            if health.total > 1 {
                return OrbitL10n.fmt("%d of %d hosts online", health.online, health.total)
            }
            if health.offline > 0 {
                return OrbitL10n.tr("Offline")
            }
            return OrbitL10n.tr("Connecting")
        }()

        return OrbitGlassContainer(spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                if chrome.state.hostCount == 0 {
                    Button {
                        pendingFooterTask?.cancel()
                        pendingFooterTask = nil
                        OrbitHaptics.trigger(.selection)
                        if isCompactOverlay {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                                store.isDrawerOpen = false
                            }
                        }
                        store.presentSheetSafely(.qrPair)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(OrbitTypography.iconSmall)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Pair Host"))
                                .font(OrbitTypography.subhead(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.chromeCircleSize, maxHeight: OrbitSpacing.chromeCircleSize)
                        .orbitGlassSurface(
                            in: Capsule(),
                            interactive: true,
                            fallbackFill: softSurfaceFill,
                            fallbackBorder: palette.hairline
                        )
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                    .accessibilityIdentifier("orbit.drawer.pairHostButton")

                    Button {
                        openDrawerSettings(initialSection: nil)
                    } label: {
                        Image(systemName: "gearshape")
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
                    .padding(.leading, -2)
                    .padding(.trailing, -2)
                    .accessibilityIdentifier("orbit.drawer.settingsButton")
                    .accessibilityLabel(OrbitL10n.tr("Settings"))
                } else {
                    Button {
                        openDrawerSettings(initialSection: nil)
                    } label: {
                        HStack(spacing: 7) {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .accessibilityHidden(true)

                                if chrome.state.hasOutdatedHosts {
                                    Circle()
                                        .fill(palette.warning)
                                        .frame(width: 6, height: 6)
                                        .offset(x: 3, y: -2)
                                        .accessibilityHidden(true)
                                }
                            }

                            Text(OrbitL10n.tr("Settings"))
                                .font(DrawerTypography.navTitle(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: OrbitSpacing.chromeCircleSize, maxHeight: OrbitSpacing.chromeCircleSize)
                        .orbitGlassSurface(
                            in: Capsule(),
                            interactive: true,
                            fallbackFill: softSurfaceFill,
                            fallbackBorder: palette.hairline
                        )
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                    .layoutPriority(health.total > 1 ? 0 : 1)
                    .accessibilityIdentifier("orbit.drawer.settingsButton")
                    .accessibilityLabel(OrbitL10n.tr("Settings"))
                    .accessibilityValue(chrome.state.hasOutdatedHosts ? OrbitL10n.tr("Update available") : "")

                    Spacer(minLength: OrbitSpacing.xs)

                    if health.shouldShowPill {
                        let isPureConnecting = health.connecting > 0 && health.offline == 0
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
                            HStack(spacing: 6) {
                                if isPureConnecting {
                                    OrbitSpinnerRingView(color: palette.warning, size: 10, lineWidth: 1.3)
                                } else {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 6, height: 6)
                                        .accessibilityHidden(true)
                                }
                                Text(pillLabel)
                                    .font(DrawerTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(health.total > 1 ? 1.0 : 0.85)
                            }
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(minHeight: OrbitSpacing.chromeCircleSize, maxHeight: OrbitSpacing.chromeCircleSize)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: true,
                                fallbackFill: softSurfaceFill,
                                fallbackBorder: palette.hairline
                            )
                            .contentShape(.hoverEffect, Capsule())
                            .hoverEffect(.highlight)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                        .fixedSize(horizontal: health.total > 1, vertical: false)
                        .accessibilityIdentifier("orbit.drawer.fleetHealthPill")
                        .accessibilityLabel(OrbitL10n.tr("Manage Hosts"))
                        .accessibilityValue(healthA11yValue)
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.sm)
        .background {
            bottomFooterVeil
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private func openDrawerSettings(initialSection: String?) {
        pendingFooterTask?.cancel()
        pendingFooterTask = nil
        OrbitHaptics.trigger(.selection)
        if isCompactOverlay {
            OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                store.isDrawerOpen = false
            }
            if reduceMotion {
                store.openSettings(initialSection: initialSection)
            } else {
                pendingFooterTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled, !store.isDrawerOpen else { return }
                    store.openSettings(initialSection: initialSection)
                    pendingFooterTask = nil
                }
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
        keepUnclassified: Bool,
        isEmptyDelete: Bool = false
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
                if !keepUnclassified {
                    store.clearStageIfActiveWorkspaceArchived(hostId: hostId, workspaceId: workspaceId)
                }
                store.reloadHostDetail(hostId)
                store.refreshSidebar()
                store.showToast(
                    isEmptyDelete
                        ? OrbitL10n.tr("Deleted workspace")
                        : keepUnclassified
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

// MARK: - Project Header Row (Equatable)

@MainActor
private struct FleetDrawerProjectHeaderRow: View, Equatable {
    let store: OrbitIosStore
    let project: FfiSidebarProjectGroup
    let isCollapsed: Bool
    let isActiveDraft: Bool
    let hasMultipleHosts: Bool
    let host: FleetDrawerChrome.Snapshot.Host?
    let meta: OrbitSidebarProjectHeaderMeta?
    let activeWorkspaces: [FfiWorkspaceSummary]
    let archivedWorkspaces: [FfiWorkspaceSummary]
    let isCompactOverlay: Bool
    let onRenameProject: (FfiSidebarProjectGroup) -> Void
    let onConfirmRemoveProject: (FfiSidebarProjectGroup) -> Void
    let onConfirmArchiveWorkspace: (String, String, String, Bool) -> Void
    let onCreateQuickWorkspace: (FfiSidebarProjectGroup, FfiWorkspaceIsolation) -> Void
    let onRestoreArchivedWorkspace: (String, String, String) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store
            && lhs.isCollapsed == rhs.isCollapsed
            && lhs.isActiveDraft == rhs.isActiveDraft
            && lhs.hasMultipleHosts == rhs.hasMultipleHosts
            && lhs.isCompactOverlay == rhs.isCompactOverlay
            && lhs.host == rhs.host
            && lhs.meta == rhs.meta
            && lhs.activeWorkspaces == rhs.activeWorkspaces
            && lhs.archivedWorkspaces == rhs.archivedWorkspaces
            && lhs.project.id == rhs.project.id
            && lhs.project.hostId == rhs.project.hostId
            && lhs.project.name == rhs.project.name
            && lhs.project.primaryCwd == rhs.project.primaryCwd
            && lhs.project.directories == rhs.project.directories
            && lhs.project.pinnedProjectId == rhs.project.pinnedProjectId
            && lhs.project.isGitRepo == rhs.project.isGitRepo
            && lhs.project.unclassifiedConversations.count == rhs.project.unclassifiedConversations.count
    }

    private var selectedRowFill: Color {
        DrawerLayout.selectedRowFill(for: palette)
    }

    private var collapsedStatusA11y: String {
        if meta?.hasCollapsedApproval == true { return OrbitL10n.tr("Approval required") }
        if meta?.hasCollapsedError == true { return OrbitL10n.tr("Error") }
        if meta?.hasCollapsedRunning == true { return OrbitL10n.tr("Working") }
        if meta?.hasCollapsedUnread == true { return OrbitL10n.tr("Unread") }
        return ""
    }

    var body: some View {
        let hostId = project.hostId
        let extraDirs = project.directories.dropFirst()
        let stateValue = OrbitL10n.tr(isCollapsed ? "Collapsed" : "Expanded")
        let a11yValue = collapsedStatusA11y.isEmpty ? stateValue : "\(stateValue), \(collapsedStatusA11y)"

        return HStack(spacing: 0) {
            Button {
                // `store.toggleProjectCollapsed` triggers the single haptic pulse (avoid double pulse).
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    store.toggleProjectCollapsed(project.id)
                }
            } label: {
                HStack(spacing: DrawerLayout.iconTitleSpacing) {
                    Image(systemName: "folder")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isActiveDraft ? palette.fgSecondary : palette.fgMuted)
                        .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                        .accessibilityHidden(true)

                    OrbitProjectTitleHostLayout(spacing: 6) {
                        HStack(spacing: 5) {
                            Text(project.name)
                                .font(DrawerTypography.projectTitle(.medium))
                                .foregroundStyle(isActiveDraft ? palette.fgPrimary : palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                                .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isCollapsed)
                                .fixedSize()
                                .layoutPriority(1)
                                .accessibilityHidden(true)
                        }

                        if hasMultipleHosts,
                           let host,
                           !host.compactLabel.isEmpty {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(palette.connectionColor(host.connectionState))
                                    .frame(width: 5.5, height: 5.5)
                                    .accessibilityHidden(true)
                                Text(host.compactLabel)
                                    .font(DrawerTypography.badge())
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.subtleFill, in: Capsule())
                        }
                    }

                    Spacer(minLength: OrbitSpacing.xs)
                }
                .padding(.leading, DrawerLayout.rowInnerLeading)
                .padding(.vertical, 6)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
            .hoverEffect(.highlight)
            .accessibilityElement(children: .combine)
            .accessibilityValue(a11yValue)

            if meta?.hasCollapsedApproval == true {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .padding(.trailing, 2)
                    .accessibilityHidden(true)
            } else if meta?.hasCollapsedError == true {
                Circle()
                    .fill(palette.danger)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 2)
                    .accessibilityHidden(true)
            } else if meta?.hasCollapsedRunning == true {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 11, lineWidth: 1.35)
                    .padding(.trailing, 2)
            } else if meta?.hasCollapsedUnread == true {
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 2)
                    .accessibilityHidden(true)
            }

            Button {
                OrbitHaptics.trigger(.selection)
                store.startNewSessionDraft(cwd: project.primaryCwd, extraDirs: Array(extraDirs), hostId: hostId)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 30, height: 30)
                    .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .hoverEffect(.highlight)
                    .frame(width: DrawerLayout.trailingActionButtonWidth, height: DrawerLayout.projectHeaderMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            .accessibilityLabel(OrbitL10n.fmt("New Conversation in %@", project.name))
        }
        .padding(.trailing, DrawerLayout.trailingActionOuterOffset)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            if let host, host.connectionState == .disconnected {
                Section {
                    Button {
                        OrbitHaptics.trigger(.action)
                        store.reconnectHost(hostId)
                    } label: {
                        Label(OrbitL10n.fmt("Reconnect %@", host.compactLabel), systemImage: "arrow.clockwise")
                    }
                }
            }

            // Group 1: Session & Directory Actions (Desktop SharedProjectMenu parity, H-03)
            Section {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.startNewSessionDraft(cwd: project.primaryCwd, extraDirs: Array(extraDirs), hostId: hostId)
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
                        onCreateQuickWorkspace(project, .local)
                    } label: {
                        Label(OrbitL10n.tr("New Local Workspace"), systemImage: "square.stack.3d.up")
                    }

                    if project.isGitRepo {
                        Button {
                            onCreateQuickWorkspace(project, .worktree)
                        } label: {
                            Label(OrbitL10n.tr("New Worktree Workspace"), systemImage: "arrow.triangle.branch")
                        }
                    }
                } label: {
                    Label(OrbitL10n.tr("Create Workspace"), systemImage: "plus.rectangle.on.folder")
                }

                Button {
                    onRenameProject(project)
                } label: {
                    Label(OrbitL10n.tr("Rename Project"), systemImage: "pencil")
                }

                if project.pinnedProjectId == nil {
                    Button {
                        store.pinProject(name: project.name, directories: [project.primaryCwd], hostId: hostId)
                    } label: {
                        Label(OrbitL10n.tr("Pin Project"), systemImage: "pin")
                    }
                }
            }

            // Group 2: Active & Archived Workspaces (H-03, project.workspaceIds parity)
            if !activeWorkspaces.isEmpty || !archivedWorkspaces.isEmpty {
                Menu {
                    if !activeWorkspaces.isEmpty {
                        Section(OrbitL10n.tr("Active Workspaces")) {
                            ForEach(activeWorkspaces, id: \.workspaceId) { ws in
                                let displayTitle = ws.title.isEmpty ? OrbitFormatters.shortPath(ws.cwd) : ws.title
                                Menu {
                                    Button {
                                        store.startNewSessionDraft(
                                            cwd: ws.cwd,
                                            extraDirs: Array(extraDirs),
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

                                    Section {
                                        Button {
                                            onConfirmArchiveWorkspace(project.hostId, ws.workspaceId, displayTitle, true)
                                        } label: {
                                            Label(OrbitL10n.tr("Dissolve (Keep Sessions)"), systemImage: "tray")
                                        }

                                        Button(role: .destructive) {
                                            onConfirmArchiveWorkspace(project.hostId, ws.workspaceId, displayTitle, false)
                                        } label: {
                                            Label(OrbitL10n.tr("Archive Workspace & Sessions"), systemImage: "archivebox")
                                        }
                                    }
                                } label: {
                                    Label(
                                        displayTitle,
                                        systemImage: ws.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up"
                                    )
                                }
                            }
                        }
                    }

                    if !archivedWorkspaces.isEmpty {
                        Section(OrbitL10n.tr("Archived Workspaces")) {
                            ForEach(archivedWorkspaces, id: \.workspaceId) { ws in
                                Button {
                                    onRestoreArchivedWorkspace(project.hostId, ws.workspaceId, ws.title)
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

                if let meta {
                    if meta.hostProjectIndex > 0 {
                        Button {
                            store.moveProject(
                                offset: -1, hostProjectSortOrderKeys: meta.hostProjectSortOrderKeys,
                                hostProjectIndex: meta.hostProjectIndex
                            )
                        } label: {
                            Label(OrbitL10n.tr("Move Project Up"), systemImage: "arrow.up")
                        }
                    }
                    if meta.hostProjectIndex + 1 < meta.hostProjectSortOrderKeys.count {
                        Button {
                            store.moveProject(
                                offset: 1, hostProjectSortOrderKeys: meta.hostProjectSortOrderKeys,
                                hostProjectIndex: meta.hostProjectIndex
                            )
                        } label: {
                            Label(OrbitL10n.tr("Move Project Down"), systemImage: "arrow.down")
                        }
                    }
                }
            }

            // Group 4: Destructive Project Management (supports both pinned & unpinned projects, C16)
            Section {
                if let pinnedId = project.pinnedProjectId {
                    Button {
                        store.unpinProject(pinnedId, hostId: project.hostId)
                    } label: {
                        Label(OrbitL10n.tr("Unpin Project"), systemImage: "pin.slash")
                    }
                }

                Button(role: .destructive) {
                    onConfirmRemoveProject(project)
                } label: {
                    Label(
                        project.pinnedProjectId != nil
                            ? OrbitL10n.tr("Remove Project")
                            : OrbitL10n.tr("Hide Project"),
                        systemImage: project.pinnedProjectId != nil ? "trash" : "eye.slash"
                    )
                }
            }
        }
    }
}

// MARK: - Conversation Rows

@MainActor
private struct MoveAgentToWorkspaceMenu: View {
    let store: OrbitIosStore
    @ObservedObject var sidebarState: OrbitSidebarState
    let hostId: String
    let agentId: String
    let currentWorkspaceId: String
    let projectId: String?
    let projectRoot: String
    let projectName: String
    let isCompactOverlay: Bool

    var body: some View {
        let workspaces = projectId.flatMap { sidebarState.curatedActiveWorkspacesByProjectId[$0] } ?? []
        let isGitRepo = projectId.flatMap { sidebarState.projectsById[$0]?.isGitRepo } ?? false
        Menu {
            if !workspaces.isEmpty {
                Section {
                    ForEach(workspaces) { ws in
                        Button {
                            store.moveAgentToWorkspace(
                                agentId: agentId,
                                targetWorkspaceId: ws.workspaceId,
                                hostId: hostId
                            )
                        } label: {
                            Label(
                                ws.title,
                                systemImage: ws.workspaceId == currentWorkspaceId ? "checkmark" : "square.stack.3d.up"
                            )
                        }
                    }
                }
            }

            Section {
                Button {
                    if isCompactOverlay { store.isDrawerOpen = false }
                    store.presentSheetSafely(.createWorkspace(
                        hostId: hostId,
                        projectRoot: projectRoot,
                        projectName: projectName,
                        isGitRepo: isGitRepo,
                        moveAgentId: agentId
                    ))
                } label: {
                    Label(OrbitL10n.tr("New Workspace…"), systemImage: "plus.rectangle.on.folder")
                }

                if !currentWorkspaceId.isEmpty {
                    Button {
                        store.moveAgentToWorkspace(
                            agentId: agentId,
                            targetWorkspaceId: nil,
                            makeUnclassified: true,
                            hostId: hostId
                        )
                    } label: {
                        Label(OrbitL10n.tr("Move to Unassigned"), systemImage: "tray")
                    }
                }
            }
        } label: {
            Label(OrbitL10n.tr("Move to Workspace"), systemImage: "folder.badge.gearshape")
        }
    }
}

@MainActor
private struct FleetDrawerConversationRow: View, Equatable {
    let store: OrbitIosStore
    let row: OrbitSidebarConversationRow
    let section: OrbitSidebarDisplayRow.Section
    let isIndented: Bool
    let hasMultipleHosts: Bool
    let hostCompactLabel: String?
    let activeGoalStatus: FfiGoalStatus?
    let isCompactOverlay: Bool
    let onRequestDelete: (String, String, String, FfiProviderKind) -> Void

    @Environment(\.orbitPalette) private var palette

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store,
              lhs.section == rhs.section,
              lhs.isIndented == rhs.isIndented,
              lhs.hasMultipleHosts == rhs.hasMultipleHosts,
              lhs.hostCompactLabel == rhs.hostCompactLabel,
              lhs.activeGoalStatus == rhs.activeGoalStatus,
              lhs.isCompactOverlay == rhs.isCompactOverlay,
              lhs.row.isSelected == rhs.row.isSelected,
              lhs.row.isPinned == rhs.row.isPinned,
              lhs.row.isUnread == rhs.row.isUnread,
              lhs.row.hasUnsentDraft == rhs.row.hasUnsentDraft,
              lhs.row.rightLabel == rhs.row.rightLabel,
              lhs.row.modelLabel == rhs.row.modelLabel,
              lhs.row.effortLabel == rhs.row.effortLabel,
              lhs.row.statusBadge == rhs.row.statusBadge,
              lhs.row.hostDisplayName == rhs.row.hostDisplayName,
              lhs.row.effectiveProjectRoot == rhs.row.effectiveProjectRoot,
              lhs.row.semanticHandle == rhs.row.semanticHandle,
              lhs.row.avatarStatusDot == rhs.row.avatarStatusDot,
              lhs.row.projectName == rhs.row.projectName,
              lhs.row.projectId == rhs.row.projectId,
              lhs.row.workspaceId == rhs.row.workspaceId,
              lhs.row.conversation.hostId == rhs.row.conversation.hostId,
              lhs.row.conversation.isWorktree == rhs.row.conversation.isWorktree else {
            return false
        }
        let la = lhs.row.conversation.agent
        let ra = rhs.row.conversation.agent
        guard la.agentId == ra.agentId,
              la.title == ra.title,
              la.cwd == ra.cwd,
              la.workspaceId == ra.workspaceId,
              la.parentAgentId == ra.parentAgentId,
              la.provider == ra.provider,
              la.handle == ra.handle,
              la.acpAgentId == ra.acpAgentId,
              la.isPersonalRouter == ra.isPersonalRouter,
              la.isAwaitingPermission == ra.isAwaitingPermission,
              la.statusLabel == ra.statusLabel,
              la.isForegroundRunning == ra.isForegroundRunning,
              la.isAsyncWorkRunning == ra.isAsyncWorkRunning,
              la.isTimerWaiting == ra.isTimerWaiting,
              la.attentionLabel == ra.attentionLabel,
              la.labels["orbit.session_tier"] == ra.labels["orbit.session_tier"] else {
            return false
        }
        if la.provider == .acp {
            if la.labels["orbit.acp_agent_id"] != ra.labels["orbit.acp_agent_id"]
                || la.labels["acp_agent_id"] != ra.labels["acp_agent_id"] {
                return false
            }
        }
        if lhs.section == .searchConversations {
            return OrbitFormatters.relativeUpdatedTime(rfc3339: la.updatedAtRfc3339)
                == OrbitFormatters.relativeUpdatedTime(rfc3339: ra.updatedAtRfc3339)
        }
        return true
    }

    private var softSurfaceFill: Color {
        DrawerLayout.softSurfaceFill(for: palette)
    }

    private var selectedRowFill: Color {
        DrawerLayout.selectedRowFill(for: palette)
    }

    private var resolvedHostLabel: String? {
        let raw = hostCompactLabel ?? row.hostDisplayName
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func displayRightLabel(agent: FfiAgentCard) -> String {
        if section == .searchConversations {
            let running = agent.isForegroundRunning || agent.isAsyncWorkRunning
            return running
                ? OrbitL10n.tr("now")
                : OrbitFormatters.relativeUpdatedTime(rfc3339: agent.updatedAtRfc3339)
        }
        return row.rightLabel == "now" ? OrbitL10n.tr("now") : row.rightLabel
    }

    private func sessionAccessibilityValue(agent: FfiAgentCard, isRunning: Bool, rightText: String) -> String {
        var parts: [String] = []
        if let label = row.statusBadge?.label, !label.isEmpty {
            parts.append(label)
        } else if isRunning {
            parts.append(OrbitL10n.tr("Working"))
        }
        let trimmedModel = row.modelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty && trimmedModel.lowercased() != "default" {
            parts.append(trimmedModel)
        }
        if !isRunning && !rightText.isEmpty {
            parts.append(rightText)
        }
        if row.isUnread {
            parts.append(OrbitL10n.tr("Unread"))
        }
        return parts.joined(separator: ", ")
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
        let isSelected = row.isSelected
        let rightText = displayRightLabel(agent: agent)
        let statusLabel = row.statusBadge?.label ?? OrbitL10n.tr("Approval required")
        let projectLabel = row.projectName.trimmingCharacters(in: .whitespacesAndNewlines)

        return Button {
            OrbitHaptics.trigger(.selection)
            store.selectAgent(hostId: hostId, agentId: agent.agentId)
        } label: {
            HStack(alignment: .center, spacing: DrawerLayout.iconTitleSpacing) {
                Group {
                    if agent.parentAgentId != nil {
                        CachedSubagentAvatarView(
                            seed: agent.agentId,
                            size: 20,
                            statusDotColor: palette.warning
                        )
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        OrbitProjectTitleHostLayout(spacing: 6) {
                            Text(agent.title.isEmpty ? OrbitL10n.tr("New Conversation") : agent.title)
                                .font(DrawerTypography.rowTitle(isSelected ? .semibold : .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if hasMultipleHosts, let hostName = resolvedHostLabel {
                                Text(hostName)
                                    .font(DrawerTypography.badge())
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(softSurfaceFill, in: Capsule())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }

                        Spacer(minLength: OrbitSpacing.xs)

                        if let goalStatus = activeGoalStatus {
                            Image(systemName: "target")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(
                                    goalStatus == .paused ? palette.warning : palette.fgMuted
                                )
                                .accessibilityLabel(OrbitL10n.tr("Active Goal"))
                        }

                        if !rightText.isEmpty {
                            Text(rightText)
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted.opacity(0.75))
                                .lineLimit(1)
                                .fixedSize()
                                .layoutPriority(2)
                        }
                    }

                    HStack(spacing: 4) {
                        Text(statusLabel)
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)

                        if !projectLabel.isEmpty {
                            Text("·")
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgFaint)
                                .accessibilityHidden(true)

                            Text(projectLabel)
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 8)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            OrbitSidebarRowButtonStyle(
                isSelected: isSelected,
                selectedFill: selectedRowFill,
                restingFill: palette.warning.opacity(palette.isDark ? 0.08 : 0.055),
                strokeColor: isSelected ? palette.warning.opacity(palette.isDark ? 0.36 : 0.28) : nil
            )
        )
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityIdentifier("orbit.drawer.agent.\(agent.agentId)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            conversationContextMenu(hostId: hostId, agent: agent)
        }
    }

    private var sessionRow: some View {
        let hostId = row.conversation.hostId
        let agent = row.conversation.agent
        let isSelected = row.isSelected
        let isUnread = row.isUnread
        let isRunning = agent.isForegroundRunning || agent.isAsyncWorkRunning
        let isEmphasized = isSelected || isUnread
        let isActiveSignal = isEmphasized || isRunning || agent.isAwaitingPermission || agent.statusLabel == "Error"
        let titleWeight: Font.Weight = isEmphasized ? .semibold : .regular
        let titleColor = isActiveSignal ? palette.fgPrimary : palette.fgPrimary.opacity(0.86)
        // C3: Strictly render subagent animal avatars ONLY for actual child subagents,
        // never for indented regular workspace conversations.
        let isCrewOrSubagent = OrbitWorkspaceNavigationLogic.isSubagentCard(
            parentAgentId: agent.parentAgentId,
            sessionTierLabel: agent.labels["orbit.session_tier"]
        )
        let rightText = displayRightLabel(agent: agent)
        let showContextProject = (section == .pinned || section == .searchConversations) && !row.projectName.isEmpty

        return Button {
            OrbitHaptics.trigger(.selection)
            store.selectAgent(hostId: hostId, agentId: agent.agentId)
        } label: {
            HStack(alignment: .center, spacing: DrawerLayout.iconTitleSpacing) {
                Group {
                    if isCrewOrSubagent {
                        CachedSubagentAvatarView(
                            seed: agent.agentId,
                            size: 20,
                            statusDotColor: avatarStatusDotColor
                        )
                    } else {
                        sessionStatusGutter(agent: agent, isUnread: isUnread, isWorktree: row.conversation.isWorktree)
                    }
                }
                .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)

                OrbitProjectTitleHostLayout(spacing: 6) {
                    Text(agent.title.isEmpty ? OrbitL10n.tr("New Conversation") : agent.title)
                        .font(DrawerTypography.rowTitle(titleWeight))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let handleTag = row.semanticHandle {
                        Text(handleTag)
                            .font(DrawerTypography.badge())
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(softSurfaceFill, in: Capsule())
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if hasMultipleHosts,
                       section == .pinned || section == .searchConversations,
                       let hostName = resolvedHostLabel {
                        Text(hostName)
                            .font(DrawerTypography.badge())
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(softSurfaceFill, in: Capsule())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: OrbitSpacing.xs)

                if row.hasUnsentDraft && !isSelected {
                    Text(OrbitL10n.tr("Draft"))
                        .font(DrawerTypography.badge(.medium))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                        .fixedSize()
                }

                if let goalStatus = activeGoalStatus {
                    Image(systemName: "target")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            goalStatus == .paused ? palette.warning : palette.fgMuted
                        )
                        .accessibilityLabel(OrbitL10n.tr("Active Goal"))
                }

                if showContextProject {
                    Text(row.projectName)
                        .font(DrawerTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 68, alignment: .trailing)
                }

                // Omit trailing "now" while the leading spinner already indicates live execution.
                if !isRunning, !rightText.isEmpty {
                    Text(rightText)
                        .font(DrawerTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.75))
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(2)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading + (isIndented ? DrawerLayout.workspaceChildIndent : 0))
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: isSelected, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityIdentifier("orbit.drawer.agent.\(agent.agentId)")
        .accessibilityValue(sessionAccessibilityValue(agent: agent, isRunning: isRunning, rightText: rightText))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            conversationContextMenu(hostId: hostId, agent: agent)
        }
    }

    @ViewBuilder
    private func conversationContextMenu(hostId: String, agent: FfiAgentCard) -> some View {
        let isPinned = row.isPinned
        let isUnread = row.isUnread
        let isSelected = row.isSelected

        if !hostId.isEmpty && !agent.isPersonalRouter {
            Section {
                Button {
                    store.renameTarget = .agent(
                        hostId: hostId,
                        agentId: agent.agentId,
                        currentTitle: agent.title,
                        currentHandle: agent.handle
                    )
                } label: {
                    Label(OrbitL10n.tr("Rename"), systemImage: "pencil")
                }

                Button {
                    store.organizeProjectWorkspaces(
                        projectRoot: row.effectiveProjectRoot,
                        agentIds: [agent.agentId],
                        autoApply: true,
                        hostId: hostId
                    )
                } label: {
                    Label(OrbitL10n.tr("AI Classify Session"), systemImage: "sparkles")
                }

                Button {
                    store.summarizeAgent(agent.agentId, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("AI Update Summary"), systemImage: "text.badge.star")
                }

                MoveAgentToWorkspaceMenu(
                    store: store,
                    sidebarState: store.sidebarState,
                    hostId: hostId,
                    agentId: agent.agentId,
                    currentWorkspaceId: agent.workspaceId,
                    projectId: row.projectId,
                    projectRoot: row.effectiveProjectRoot,
                    projectName: row.projectName,
                    isCompactOverlay: isCompactOverlay
                )
            }

            Section {
                Button {
                    store.togglePinThread(hostId: hostId, agentId: agent.agentId)
                } label: {
                    Label(
                        OrbitL10n.tr(isPinned ? "Unpin" : "Pin"),
                        systemImage: isPinned ? "pin.slash" : "pin"
                    )
                }

                if isUnread {
                    Button {
                        store.markAgentRead(hostId: hostId, agentId: agent.agentId)
                    } label: {
                        Label(OrbitL10n.tr("Mark Read"), systemImage: "checkmark.bubble")
                    }
                } else if !isSelected {
                    Button {
                        store.markAgentUnread(hostId: hostId, agentId: agent.agentId)
                    } label: {
                        Label(OrbitL10n.tr("Mark Unread"), systemImage: "circle.inset.filled")
                    }
                }
            }
        }

        if !agent.isPersonalRouter {
            let canForkWorktree = row.projectId.flatMap { store.sidebarState.projectsById[$0]?.isGitRepo }
                ?? store.isActiveFolderGitRepo(hostId: hostId, cwd: agent.cwd)
            Section {
                Button {
                    store.startNewSessionDraft(cwd: agent.cwd, provider: agent.provider, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("New Conversation Here"), systemImage: "square.and.pencil")
                }

                Button {
                    store.forkConversationScoped(hostId: hostId, agentId: agent.agentId, worktree: false)
                } label: {
                    Label(OrbitL10n.tr("Fork"), systemImage: "arrow.triangle.branch")
                }

                if canForkWorktree {
                    Button {
                        store.forkConversationScoped(hostId: hostId, agentId: agent.agentId, worktree: true)
                    } label: {
                        Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "folder.badge.plus")
                    }
                }

                if !agent.workspaceId.isEmpty {
                    Button {
                        if isCompactOverlay { store.isDrawerOpen = false }
                        store.openWorkspaceBoard(workspaceId: agent.workspaceId, hostId: hostId)
                    } label: {
                        Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                    }
                }

                Button {
                    store.openTerminal(inCwd: agent.cwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Terminal"), systemImage: "terminal")
                }

                // C8: Restrict Detach strictly to child subagents (not normal workspace sessions).
                if agent.parentAgentId != nil {
                    Button {
                        store.detachAgent(agent.agentId, hostId: hostId)
                    } label: {
                        Label(OrbitL10n.tr("Detach Subagent"), systemImage: "arrow.up.right.square")
                    }
                }
            }
        }

        Section {
            Button {
                store.copyThreadTranscript(hostId: hostId, agentId: agent.agentId)
            } label: {
                Label(OrbitL10n.tr("Copy Transcript"), systemImage: "doc.on.doc")
            }

            Button {
                if isCompactOverlay { store.isDrawerOpen = false }
                store.presentSheetSafely(.transcriptExport(hostId: hostId, agentId: agent.agentId))
            } label: {
                Label(OrbitL10n.tr("Export Transcript"), systemImage: "square.and.arrow.up")
            }

            if !agent.isPersonalRouter {
                Button {
                    store.copyPathToClipboard(agent.cwd)
                } label: {
                    Label(OrbitL10n.tr("Copy Path"), systemImage: "square.on.square")
                }
            }

            Button {
                UIPasteboard.general.string = agent.agentId
                store.refreshPasteboardAvailability()
                OrbitHaptics.trigger(.light)
                store.showToast(OrbitL10n.tr("Copied thread ID"))
            } label: {
                Label(OrbitL10n.tr("Copy Thread ID"), systemImage: "number")
            }
        }

        if !agent.isPersonalRouter {
            Section {
                // Archive is reversible (undo toast + Archived Threads sheet), so keep it non-destructive.
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.archiveSession(agent.agentId, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
                }

                Button(role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    onRequestDelete(hostId, agent.agentId, agent.title, agent.provider)
                } label: {
                    Label(OrbitL10n.tr("Delete Permanently"), systemImage: "trash")
                }
            }
        }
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
                .accessibilityHidden(true)
        } else if agent.statusLabel == "Error" {
            Circle()
                .fill(palette.danger)
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        } else if agent.isForegroundRunning || agent.isAsyncWorkRunning {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 11.5, lineWidth: 1.35)
        } else if isUnread && agent.attentionLabel == "manual_unread" {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        } else if agent.isTimerWaiting {
            Image(systemName: "alarm")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted.opacity(0.8))
                .accessibilityHidden(true)
        } else if isUnread {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        } else if isWorktree {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.fgMuted.opacity(0.6))
                .accessibilityHidden(true)
        } else {
            Color.clear
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Sidebar Chrome Snapshot, Button Styles & Inline Title/Host Layout

// Wave 1's row projection deliberately excludes drawer navigation and badge state.
@MainActor
private final class FleetDrawerChrome: ObservableObject {
    struct Snapshot: Equatable {
        struct Host: Equatable {
            let compactLabel: String
            let connectionState: FfiConnectionState
        }

        struct HostEntry: Identifiable, Equatable {
            let hostId: String
            let compactLabel: String
            let statusDetail: String
            let statusSymbolName: String
            let connectionState: FfiConnectionState
            let pendingApprovalCount: UInt32

            var id: String { hostId }
        }

        let hostCount: Int
        let firstHostId: String?
        let hostsById: [String: Host]
        let hostEntries: [HostEntry]
        let fleetHealth: OrbitFleetHealthSummary
        let selectedHostId: String?
        let normalizedDraftPathKey: String?
        let hasLocalDaemon: Bool
        let hasOutdatedHosts: Bool
        let isPersonalAgentSelected: Bool
        let isShowingGlobalOverview: Bool
        let isShowingPersonalAgentSetup: Bool
        let isAutomationsSelected: Bool
        let hasRouterAgent: Bool
        let pendingApprovals: Int
        let personalAgentNeedsYouCount: Int
        let activeScheduleCount: Int
        let archivedCount: Int
        let sort: OrbitSidebarProjectSort
        let filter: OrbitSidebarThreadFilter
        let activeGoalStatusByAgentKey: [String: FfiGoalStatus]

        private static func hostStatusSymbol(for host: FfiHostCard) -> String {
            switch host.connectionState {
            case .onlineDirect:
                return (host.viaSshTunnel || host.routeMode == .sshTunnel)
                    ? "lock.shield"
                    : "bolt.horizontal.circle"
            case .onlineRelay:
                return "cloud"
            case .connectingDirect, .connectingRelay:
                return "arrow.triangle.2.circlepath"
            case .disconnected:
                return "wifi.slash"
            }
        }

        @MainActor init(store: OrbitIosStore) {
            let hosts = store.hosts
            hostCount = hosts.count
            firstHostId = hosts.first?.hostId
            var map: [String: Host] = [:]
            var entries: [HostEntry] = []
            entries.reserveCapacity(hosts.count)
            for host in hosts {
                let compact = OrbitFormatters.compactHostLabel(for: host, in: hosts)
                if map[host.hostId] == nil {
                    map[host.hostId] = Host(compactLabel: compact, connectionState: host.connectionState)
                }
                let route = OrbitFormatters.compactTopBarConnectionLabel(for: host)
                let detail = host.lastPingMs.map { "\(route) · \($0)ms" } ?? route
                entries.append(
                    HostEntry(
                        hostId: host.hostId,
                        compactLabel: compact,
                        statusDetail: detail,
                        statusSymbolName: Self.hostStatusSymbol(for: host),
                        connectionState: host.connectionState,
                        pendingApprovalCount: host.pendingApprovalCount
                    )
                )
            }
            hostsById = map
            hostEntries = entries
            fleetHealth = OrbitFleetHealthLogic.summarize(phases: hosts.map { host in
                switch host.connectionState {
                case .onlineDirect: return .onlineDirect
                case .onlineRelay: return .onlineRelay
                case .connectingDirect: return .connectingDirect
                case .connectingRelay: return .connectingRelay
                case .disconnected: return .disconnected
                }
            })
            selectedHostId = store.selectedHostId
            if store.isDraftNewSession, let hid = store.selectedHostId {
                normalizedDraftPathKey = OrbitSidebarProjectionBuilder.pathKey(hid, store.activeCwd)
            } else {
                normalizedDraftPathKey = nil
            }
            hasLocalDaemon = store.localDaemonUri != nil
            hasOutdatedHosts = !store.outdatedOnlineHosts.isEmpty
            isPersonalAgentSelected = store.isActiveAgentPersonalAgent || store.isShowingPersonalAgentSetup
            isShowingGlobalOverview = store.isShowingGlobalOverview
            isShowingPersonalAgentSetup = store.isShowingPersonalAgentSetup
            isAutomationsSelected = store.activeSheet == .automations
            hasRouterAgent = store.resolvedPersonalAgentRef != nil
            pendingApprovals = Int(store.totalPendingApprovals)
            personalAgentNeedsYouCount = Int(
                store.personalAgentBriefing?.counts.needsYou ?? store.totalPendingApprovals
            )
            activeScheduleCount = store.cachedActiveScheduleCount
            archivedCount = store.archivedAgentsCount
            sort = store.sidebarProjectSort
            filter = store.sidebarThreadFilter

            var goalStatuses: [String: FfiGoalStatus] = [:]
            for (hid, detail) in store.hostDetailsByHostId {
                for goal in detail.goalRuns where OrbitGoalShelfModel.isActiveOrPaused(goal.status) {
                    goalStatuses["\(hid)::\(goal.agentId)"] = goal.status
                }
            }
            if let hid = store.selectedHostId, !hid.isEmpty {
                for goal in store.goalRuns where OrbitGoalShelfModel.isActiveOrPaused(goal.status) {
                    goalStatuses["\(hid)::\(goal.agentId)"] = goal.status
                }
            }
            activeGoalStatusByAgentKey = goalStatuses
        }
    }

    @Published private(set) var state: Snapshot
    private var subscription: AnyCancellable?
    private let isCompactOverlay: Bool
    private var isVisible: Bool
    private var isDirtyWhileHidden = false

    @MainActor
    func setVisible(_ visible: Bool, store: OrbitIosStore) {
        guard isVisible != visible else { return }
        isVisible = visible
        if visible && isDirtyWhileHidden {
            isDirtyWhileHidden = false
            let next = Snapshot(store: store)
            if state != next { state = next }
        }
    }

    init(store: OrbitIosStore, isCompactOverlay: Bool) {
        self.isCompactOverlay = isCompactOverlay
        self.isVisible = !isCompactOverlay || store.isDrawerOpen
        state = Snapshot(store: store)
        func changes<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never> where P.Failure == Never {
            publisher.dropFirst().map { _ in () }.eraseToAnyPublisher()
        }

        subscription = Publishers.MergeMany([
            changes(store.$hosts),
            changes(store.$selectedHostId.removeDuplicates()),
            changes(store.$selectedAgentId.removeDuplicates()),
            changes(store.$activeCwd.removeDuplicates()),
            changes(store.$localDaemonUri.removeDuplicates()),
            changes(store.$isShowingGlobalOverview.removeDuplicates()),
            changes(store.$isShowingPersonalAgentSetup.removeDuplicates()),
            changes(store.$personalAgentBriefing),
            changes(store.$goalRuns),
            changes(store.$activeSheet),
            changes(store.$routerHostCandidates),
            changes(store.$totalPendingApprovals.removeDuplicates()),
            changes(store.$cachedActiveScheduleCount.removeDuplicates()),
            changes(store.$hostDetailsByHostId.map { details in
                details.mapValues { detail in
                    let activeGoalSig = detail.goalRuns
                        .filter { OrbitGoalShelfModel.isActiveOrPaused($0.status) }
                        .map { "\($0.agentId):\($0.status)" }
                        .sorted()
                    return "\(detail.archivedAgents.count)|\(activeGoalSig.joined(separator: ","))"
                }
            }.removeDuplicates()),
            changes(
                store.$currentHostDetail
                    .map { detail -> (String, Int, String?)? in
                        guard let detail else { return nil }
                        let routerId = detail.agents.first(where: \.isPersonalRouter)?.agentId
                        return (detail.host.hostId, detail.archivedAgents.count, routerId)
                    }
                    .removeDuplicates { lhs, rhs in
                        lhs?.0 == rhs?.0 && lhs?.1 == rhs?.1 && lhs?.2 == rhs?.2
                    }
            ),
            changes(store.$sidebarProjectSort.removeDuplicates()),
            changes(store.$sidebarThreadFilter.removeDuplicates()),
            changes(
                store.stageState.$agentStage
                    .filter { [weak store] _ in !isCompactOverlay || store?.isDrawerOpen == true }
                    .map { $0?.agent?.isPersonalRouter }
                    .removeDuplicates()
            )
        ])
        // Published values arrive before the store's setters finish. Read once after the update.
        .debounce(for: .zero, scheduler: RunLoop.main)
        .sink { [weak self, weak store] in
            guard let self, let store else { return }
            guard self.isVisible else {
                self.isDirtyWhileHidden = true
                return
            }
            let next = Snapshot(store: store)
            if state != next { state = next }
        }
    }
}

private extension View {
    @ViewBuilder
    func orbitZeroListSectionSpacing() -> some View {
        if #available(iOS 17.0, *) {
            self.listSectionSpacing(0)
        } else {
            self
        }
    }
}

private struct OrbitSidebarRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    var selectedFill: Color? = nil
    var restingFill: Color = .clear
    var strokeColor: Color? = nil
    var cornerRadius: CGFloat = DrawerLayout.rowCornerRadius

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    func makeBody(configuration: Configuration) -> some View {
        let baseFill = isSelected ? (selectedFill ?? palette.activeRowFill) : restingFill
        let strokeWidth = max(1.0 / max(displayScale, 1.0), 0.75)
        configuration.label
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(baseFill)
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(palette.activeRowFill)
                        .opacity(configuration.isPressed ? (isSelected ? 0.55 : 0.88) : 0)
                }
            }
            .overlay {
                if let strokeColor {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: strokeWidth)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

private struct OrbitChromePressButtonStyle: ButtonStyle {
    var usesNativeGlass: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if usesNativeGlass {
                configuration.label
            } else {
                fallbackBody(configuration)
            }
        } else {
            fallbackBody(configuration)
        }
        #else
        fallbackBody(configuration)
        #endif
    }

    private func fallbackBody(_ configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.76 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Flush-left inline layout placing a primary title followed by a tight `spacing` gap (`6pt`) and 0–2 compact badges
/// without hard-capping badge widths when spare room exists or starving short titles on narrow `260pt` sidebars.
private struct OrbitProjectTitleHostLayout: Layout {
    var spacing: CGFloat = 6

    private static func safeExtent(_ value: CGFloat) -> CGFloat {
        value.isFinite && value > 0 ? value : 0
    }

    private func computeWidths(maxWidth: CGFloat?, subviews: Subviews) -> [CGFloat] {
        guard !subviews.isEmpty else { return [] }
        if subviews.count == 1 {
            if let maxWidth, maxWidth.isFinite {
                guard maxWidth > 0 else { return [0] }
                let measured = subviews[0].sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                return [min(maxWidth, Self.safeExtent(measured.width))]
            }
            return [Self.safeExtent(subviews[0].sizeThatFits(.unspecified).width)]
        }

        let ideals = subviews.map { Self.safeExtent($0.sizeThatFits(.unspecified).width) }
        let totalSpacing = spacing * CGFloat(subviews.count - 1)
        let totalIdeal = ideals.reduce(0, +) + totalSpacing
        guard let maxWidth, maxWidth.isFinite else {
            return ideals
        }
        if maxWidth <= 0 {
            return Array(repeating: 0, count: subviews.count)
        }
        if totalIdeal <= maxWidth {
            return ideals
        }

        let badgeCount = subviews.count - 1
        let budget = max(0, maxWidth - totalSpacing)
        let primaryIdeal = ideals[0]
        let badgeIdeals = Array(ideals.dropFirst())
        let badgeIdealSum = badgeIdeals.reduce(0, +)

        let primaryWidth: CGFloat
        if primaryIdeal <= floor(budget * 0.45) {
            primaryWidth = primaryIdeal
        } else {
            let shareRatio: CGFloat = badgeCount == 1 ? 0.36 : 0.44
            let minRatio: CGFloat = badgeCount == 1 ? 0.54 : 0.48
            let badgeShareCap = min(badgeIdealSum, max(44 * CGFloat(badgeCount), floor(budget * shareRatio)))
            let primaryMin = min(primaryIdeal, floor(budget * minRatio))
            primaryWidth = min(budget, max(min(primaryIdeal, budget - badgeShareCap), primaryMin))
        }

        var remaining = max(0, budget - primaryWidth)
        var widths: [CGFloat] = [Self.safeExtent(primaryWidth)]
        if badgeIdealSum <= 0 {
            widths.append(contentsOf: Array(repeating: 0, count: badgeCount))
        } else {
            for idx in 0..<badgeCount {
                let ideal = badgeIdeals[idx]
                let share: CGFloat
                if idx == badgeCount - 1 {
                    share = min(ideal, remaining)
                } else {
                    let ratio = ideal / max(badgeIdealSum, 1)
                    share = min(ideal, floor(remaining * (ratio.isFinite ? ratio : 0)))
                }
                let allocated = Self.safeExtent(share)
                widths.append(allocated)
                remaining = max(0, remaining - allocated)
            }
        }
        return widths
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let widths = computeWidths(maxWidth: proposal.width, subviews: subviews)
        var totalWidth: CGFloat = 0
        var maxHeight: CGFloat = 0
        for (idx, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: widths[idx], height: proposal.height))
            if idx > 0 { totalWidth += spacing }
            totalWidth += min(widths[idx], Self.safeExtent(size.width))
            maxHeight = max(maxHeight, Self.safeExtent(size.height))
        }
        let clampedWidth: CGFloat
        if let maxWidth = proposal.width, maxWidth.isFinite {
            clampedWidth = min(Self.safeExtent(maxWidth), totalWidth)
        } else {
            clampedWidth = totalWidth
        }
        return CGSize(width: Self.safeExtent(clampedWidth), height: Self.safeExtent(maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return }
        let widths = computeWidths(maxWidth: bounds.width, subviews: subviews)
        var x = bounds.minX
        for (idx, subview) in subviews.enumerated() {
            let targetWidth = Self.safeExtent(min(widths[idx], bounds.maxX - x))
            let measured = subview.sizeThatFits(ProposedViewSize(width: targetWidth, height: bounds.height))
            let placedWidth = min(targetWidth, Self.safeExtent(measured.width))
            let placedHeight = Self.safeExtent(measured.height)
            subview.place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: placedWidth, height: placedHeight)
            )
            x += placedWidth + spacing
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

    private struct HostRowEntry: Identifiable, Equatable {
        let hostId: String
        let compactLabel: String
        let detail: String
        let connectionState: FfiConnectionState
        let pendingApprovalCount: UInt32
        let isSelected: Bool

        var id: String { hostId }
    }

    private func makeHostEntries() -> [HostRowEntry] {
        let hosts = store.hosts
        let selectedId = store.selectedHostId
        return hosts.map { h in
            let compactLabel = OrbitFormatters.compactHostLabel(for: h, in: hosts)
            let route = OrbitFormatters.compactTopBarConnectionLabel(for: h)
            let detail = h.lastPingMs.map { "\(route) · \($0)ms" } ?? route
            return HostRowEntry(
                hostId: h.hostId,
                compactLabel: compactLabel,
                detail: detail,
                connectionState: h.connectionState,
                pendingApprovalCount: h.pendingApprovalCount,
                isSelected: h.hostId == selectedId
            )
        }
    }

    var body: some View {
        let entries = makeHostEntries()
        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: title)
                .padding(.horizontal, 10)

            ViewThatFits(in: .vertical) {
                hostRowsStack(entries: entries)

                ScrollView(.vertical, showsIndicators: true) {
                    hostRowsStack(entries: entries)
                }
                .frame(height: 260)
            }
            .frame(maxHeight: 260)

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

    private func hostRowsStack(entries: [HostRowEntry]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(entries) { entry in
                OrbitPopoverOptionRow(
                    title: entry.compactLabel,
                    subtitle: entry.detail,
                    isSelected: entry.isSelected,
                    action: {
                        onSelectHost(entry.hostId)
                    },
                    leading: {
                        Circle()
                            .fill(palette.connectionColor(entry.connectionState))
                            .frame(width: 7, height: 7)
                            .frame(width: 16, alignment: .center)
                            .accessibilityHidden(true)
                    },
                    trailingBadge: {
                        if entry.pendingApprovalCount > 0 {
                            Text("\(entry.pendingApprovalCount)")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .monospacedDigit()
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
