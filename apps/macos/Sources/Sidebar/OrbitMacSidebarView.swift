import AppKit
import SwiftUI

// MARK: - Raycast Agents + Apple HIG Native Multi-Host macOS Sidebar
// Hosted inside AppKit `NSSplitViewItem(sidebarWithViewController:)` so macOS 14/15 vibrancy
// and macOS 26/27 Liquid Glass apply automatically with zero manual NSVisualEffectView hacks.

/// Canonical native macOS SF Symbols for top-level sidebar navigation rows.
enum OrbitMacSidebarNavIcon {
    static let newConversation = "plus"
    static let automations = "clock"
    static let personalAgent = "sparkles"
}

/// Non-observable memoization holder keyed on O(1) monotonic snapshot versions (`sidebarSnapshotVersion`
/// and `hostsVersion`) plus a structural `FlatRowsKey` so hover, appearance, rename, and unrelated store
/// ticks reuse both the parsed structural index and the flattened `[OrbitSidebarFlatRow]` array in O(1).
@MainActor
private final class OrbitMacSidebarIndexCache {
    struct FlatRowsKey: Equatable {
        let sidebarSnapshotVersion: UInt64
        let hostsVersion: UInt64
        let selectedHostId: String?
        let selectedAgentId: String?
        let activeCwdScalar: String
        let isConversationMode: Bool
        let isDraftNewSession: Bool
        let hasFilterActive: Bool
        let bootIsReady: Bool
        let collapsedProjectIds: Set<String>
        let collapsedWorkspaceIds: Set<String>
        let expandedWorkspaceIds: Set<String>
        let expandedMoreProjectIds: Set<String>
        let filterQuery: String
        let nonEmptyDraftKeys: Set<String>
        let keyboardFocusedKey: String?
        let hiddenProjectKeys: Set<String>
        let threadManualOrder: [String: [String]]
        let sortMode: FfiSidebarProjectSort
        let organizeStatusByProjectKey: [String: FfiWorkspaceOrganizeStatus]
        let inlineCreateGroupTarget: OrbitMacInlineCreateGroupTarget?
    }

    private var cached: OrbitMacSidebarStructuralIndex?
    private var cachedSidebarVersion: UInt64 = .max
    private var cachedHostsVersion: UInt64 = .max
    private var cachedFlatRowsKey: FlatRowsKey?
    private var cachedFlatRows: [OrbitSidebarFlatRow] = []

    func resolve(
        sidebar: FfiFleetSidebar?,
        sidebarSnapshotVersion: UInt64,
        hosts: [FfiHostCard],
        hostsVersion: UInt64
    ) -> OrbitMacSidebarStructuralIndex {
        if let cached,
           cachedSidebarVersion == sidebarSnapshotVersion,
           cachedHostsVersion == hostsVersion {
            return cached
        }
        let rebuilt = OrbitMacSidebarStructuralIndex(
            sidebar: sidebar,
            hosts: hosts
        )
        cached = rebuilt
        cachedSidebarVersion = sidebarSnapshotVersion
        cachedHostsVersion = hostsVersion
        cachedFlatRowsKey = nil
        return rebuilt
    }

    func resolveFlatRows(
        index: OrbitMacSidebarStructuralIndex,
        key: FlatRowsKey,
        isProjectCollapsed: (FfiSidebarProjectGroup) -> Bool,
        isWorkspaceExpanded: @escaping (FfiSidebarWorkspaceGroup) -> Bool
    ) -> [OrbitSidebarFlatRow] {
        if cachedFlatRowsKey == key {
            return cachedFlatRows
        }
        let rows = index.buildFlatRows(
            selectedHostId: key.selectedHostId,
            selectedAgentId: key.selectedAgentId,
            activeCwd: key.activeCwdScalar,
            isConversationMode: key.isConversationMode,
            isDraftNewSession: key.isDraftNewSession,
            hasFilterActive: key.hasFilterActive,
            bootIsReady: key.bootIsReady,
            isProjectCollapsed: isProjectCollapsed,
            collapsedWorkspaceIds: key.collapsedWorkspaceIds,
            expandedMoreProjectIds: key.expandedMoreProjectIds,
            isWorkspaceExpanded: isWorkspaceExpanded,
            filterQuery: key.filterQuery,
            nonEmptyDraftKeys: key.nonEmptyDraftKeys,
            keyboardFocusedKey: key.keyboardFocusedKey,
            hiddenProjectKeys: key.hiddenProjectKeys,
            threadManualOrder: key.threadManualOrder,
            sortMode: key.sortMode,
            organizeStatusByProjectKey: key.organizeStatusByProjectKey,
            inlineCreateGroupTarget: key.inlineCreateGroupTarget
        )
        cachedFlatRowsKey = key
        cachedFlatRows = rows
        return rows
    }
}

private struct OrbitRemoteFolderPickerSheetItem: Identifiable {
    let host: FfiHostCard
    var id: String { host.hostId }
}

// MARK: - Main Sidebar View (Single Flat Virtualized LazyVStack)

struct OrbitMacSidebarView: View {
    private static let remoteFolderPickerSlot = "remoteFolderPicker"

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var sheetHostState: OrbitMacWindowSheetHostState? = nil
    let onNewSession: (_ hostId: String?, _ cwd: String?) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let nativeMetrics = OrbitMacNativeSidebarMetrics.shared
    @State private var indexCache = OrbitMacSidebarIndexCache()
    @State private var actionRouter = OrbitMacSidebarActionRouter()
    @State private var inlineDragController = OrbitMacSidebarInlineDragController()
    @State private var presentedRemoteFolderItem: OrbitRemoteFolderPickerSheetItem?

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sizing = nativeMetrics.sizing
        let sidebar = store.fleet.sidebar
        let hosts = store.fleet.hosts
        let sidebarSnapshotVersion = store.fleet.sidebarSnapshotVersion
        let hostsVersion = store.fleet.hostsVersion
        let structuralIndex = indexCache.resolve(
            sidebar: sidebar,
            sidebarSnapshotVersion: sidebarSnapshotVersion,
            hosts: hosts,
            hostsVersion: hostsVersion
        )
        let _ = actionRouter.bind(
            store: store,
            preferences: preferences,
            structuralIndex: structuralIndex,
            onNewSession: onNewSession
        )
        let hasFilterActive = store.fleet.filter == .activeUnread
        let activeFilterQuery = store.ui.isSidebarFilterOpen ? store.ui.sidebarFilterQuery : ""
        let flatRowsKey = OrbitMacSidebarIndexCache.FlatRowsKey(
            sidebarSnapshotVersion: sidebarSnapshotVersion,
            hostsVersion: hostsVersion,
            selectedHostId: store.fleet.selectedHostId,
            selectedAgentId: store.fleet.selectedAgentId,
            activeCwdScalar: store.activeCwdScalar,
            isConversationMode: store.workspacePanel == .conversation,
            isDraftNewSession: store.isDraftNewSession,
            hasFilterActive: hasFilterActive,
            bootIsReady: store.bootState == .ready,
            collapsedProjectIds: store.collapsedProjectIds,
            collapsedWorkspaceIds: store.collapsedWorkspaceIds,
            expandedWorkspaceIds: store.sidebarPrefs.expandedWorkspaceIds,
            expandedMoreProjectIds: store.expandedMoreProjectIds,
            filterQuery: activeFilterQuery,
            nonEmptyDraftKeys: store.composer.nonEmptyDraftKeys,
            keyboardFocusedKey: store.ui.isSidebarFilterOpen ? store.ui.sidebarKeyboardFocusedKey : nil,
            hiddenProjectKeys: store.sidebarPrefs.hiddenProjectKeys,
            threadManualOrder: store.sidebarPrefs.threadManualOrder,
            sortMode: store.fleet.sort,
            organizeStatusByProjectKey: store.cachedOrganizeStatusByProjectKey,
            inlineCreateGroupTarget: store.ui.inlineCreateGroupTarget
        )
        let flatRows = indexCache.resolveFlatRows(
            index: structuralIndex,
            key: flatRowsKey,
            isProjectCollapsed: { store.isProjectCollapsed($0) },
            isWorkspaceExpanded: { store.isWorkspaceExpandedInSidebar($0) }
        )
        let displayFlatRows = OrbitMacSidebarDragGeometry.applyOptimisticOrder(
            rows: flatRows,
            pinnedThreadKeys: inlineDragController.optimisticPinnedKeys,
            projectIds: inlineDragController.optimisticProjectIds
        )
        let _ = {
            actionRouter.inlineDragController = inlineDragController
            actionRouter.currentFlatRows = displayFlatRows
            actionRouter.currentSizing = sizing
        }()
        let visibleNavItems = store.ui.isSidebarFilterOpen
            ? OrbitMacSidebarPresentation.visibleNavigationItems(from: displayFlatRows)
            : []

        VStack(spacing: 0) {
            // 1. Top Global Navigation isolated in a child View so PA badge updates never re-run buildFlatRows
            OrbitMacSidebarTopNavSection(
                store: store,
                sizing: sizing,
                palette: palette,
                onNewSession: { onNewSession(nil, nil) }
            )

            // 1b. Collapsible Native NSSearchField Inline Filter Bar (⌘⇧F)
            if store.ui.isSidebarFilterOpen {
                sidebarInlineFilterBar(
                    navItems: visibleNavItems,
                    sizing: sizing,
                    palette: palette
                )
                .padding(.horizontal, sizing.horizontalOuterPadding)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            OrbitMacNativeSidebarSeparator()

            // 2. Truly Virtualized Flat Mission-Control Body (Single LazyVStack + Native Overlay Scrollbar)
            ScrollViewReader { scrollProxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: sizing.rowSpacing) {
                        ForEach(displayFlatRows) { row in
                            let isDragged = inlineDragController.isRowDragged(row)
                            let isSettling = inlineDragController.isRowSettling(row)
                            let isProjectHeaderDrag: Bool = {
                                if case .projectHeader = row { return true }
                                return false
                            }()
                            let isProjectBlockChild: Bool = {
                                guard isDragged, !isProjectHeaderDrag,
                                      case .projectBlock = inlineDragController.session?.kind else {
                                    return false
                                }
                                return true
                            }()
                            let isCrossScopeTarget = inlineDragController.isCrossScopeHighlightRow(row)
                            let rowOffsetY = inlineDragController.rowOffsetY(for: row)
                            let cornerRadius: CGFloat = {
                                switch row {
                                case .workspaceEmptyHint, .projectEmptyFiltered, .projectShowMore, .projectShowLess:
                                    return sizing.secondaryCornerRadius
                                default:
                                    return sizing.rowCornerRadius
                                }
                            }()

                            flatRowView(
                                row,
                                sizing: sizing,
                                structuralIndex: structuralIndex,
                                palette: palette
                            )
                            .id(row.id)
                            .background {
                                if isProjectBlockChild {
                                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                        .fill(palette.elevated.opacity(0.96))
                                }
                            }
                            .orbitLiveSwapLiftSurface(
                                isDragged: isDragged && !isProjectBlockChild,
                                isSettling: isSettling,
                                cornerRadius: cornerRadius,
                                palette: palette
                            )
                            .overlay {
                                if isCrossScopeTarget {
                                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                        .strokeBorder(palette.accentSky, lineWidth: 1.5)
                                        .background(
                                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                                .fill(palette.accentSky.opacity(0.09))
                                        )
                                        .allowsHitTesting(false)
                                }
                            }
                            .offset(y: rowOffsetY)
                            .zIndex(isDragged ? (isProjectHeaderDrag ? 11 : 10) : 0)
                            .animation(
                                isDragged
                                    ? nil
                                    : OrbitMotion.resolve(
                                        OrbitLiveSwapMath.neighborSpring,
                                        reduceMotion: reduceMotion
                                    ),
                                value: inlineDragController.session?.overIndex
                            )
                            .animation(
                                isDragged
                                    ? nil
                                    : OrbitMotion.resolve(
                                        OrbitLiveSwapMath.neighborSpring,
                                        reduceMotion: reduceMotion
                                    ),
                                value: inlineDragController.session?.crossScopeTarget
                            )
                        }
                    }
                    .padding(.horizontal, sizing.horizontalOuterPadding)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                }
                .orbitGlassScrollEdgeEffect(.vertical)
                .onChange(of: store.sidebarScrollToSelectedNonce, initial: true) { _, _ in
                    guard let scope = store.activeScope else { return }
                    let targetKey = OrbitMacSidebarPresentation.threadKey(hostId: scope.hostId, agentId: scope.agentId)
                    let scrollTargetId: String = {
                        if displayFlatRows.contains(where: { $0.id == targetKey }) {
                            return targetKey
                        }
                        if let collapsedWsRow = displayFlatRows.first(where: { row in
                            if case let .workspaceHeader(model) = row {
                                return model.collapsedHasSelectedMember
                            }
                            return false
                        }) {
                            return collapsedWsRow.id
                        }
                        return targetKey
                    }()
                    DispatchQueue.main.async {
                        scrollProxy.scrollTo(scrollTargetId, anchor: .center)
                    }
                }
                .onChange(of: store.ui.sidebarKeyboardFocusedKey) { _, focusedKey in
                    guard let focusedKey, store.ui.isSidebarFilterOpen else { return }
                    DispatchQueue.main.async {
                        scrollProxy.scrollTo(focusedKey, anchor: .center)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    // 3. Floating Liquid Glass Sidebar Footer isolated in a child View so updater status ticks never re-run buildFlatRows
                    OrbitMacSidebarFooterView(
                        store: store,
                        palette: palette,
                        sizing: sizing,
                        onOpenSettings: onOpenSettings
                    )
                    .orbitContextMenuBlocker()
                }
            }
        }
        .background {
            if palette.isDark {
                palette.groupedCanvas.opacity(0.28)
                    .ignoresSafeArea()
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: store.ui.isSidebarFilterOpen)
        .environment(\.orbitPalette, palette)
        .onAppear {
            OrbitSidebarRelativeClock.shared.sidebarDidAppear()
            syncRemoteFolderPickerPresentation(hostsById: structuralIndex.hostsById)
        }
        .onDisappear {
            inlineDragController.resetForDisappear()
            actionRouter.clearActiveDragPayload()
            if presentedRemoteFolderItem != nil {
                presentedRemoteFolderItem = nil
                sheetHostState?.releaseSlot(Self.remoteFolderPickerSlot)
            }
            OrbitSidebarRelativeClock.shared.sidebarDidDisappear()
        }
        .onChange(of: sidebarSnapshotVersion) { _, nextVersion in
            inlineDragController.syncSnapshotVersion(nextVersion)
        }
        .onChange(of: store.remoteFolderPickerHostId, initial: true) { _, _ in
            syncRemoteFolderPickerPresentation(hostsById: structuralIndex.hostsById)
        }
        .onChange(of: sheetHostState?.isActiveHost ?? true, initial: true) { _, _ in
            syncRemoteFolderPickerPresentation(hostsById: structuralIndex.hostsById)
        }
        .onChange(of: hostsVersion) { _, _ in
            syncRemoteFolderPickerPresentation(hostsById: structuralIndex.hostsById)
        }
        .sheet(
            item: $presentedRemoteFolderItem,
            onDismiss: {
                let owned = sheetHostState?.ownsSlot(Self.remoteFolderPickerSlot) ?? true
                sheetHostState?.releaseSlot(Self.remoteFolderPickerSlot)
                if owned {
                    store.remoteFolderPickerHostId = nil
                }
            }
        ) { item in
            OrbitMacRemoteFolderPickerSheet(
                store: store,
                host: item.host,
                onDismiss: {
                    presentedRemoteFolderItem = nil
                    sheetHostState?.releaseSlot(Self.remoteFolderPickerSlot)
                    store.remoteFolderPickerHostId = nil
                }
            )
            .environment(\.orbitPalette, palette)
        }
    }

    private func syncRemoteFolderPickerPresentation(hostsById: [String: FfiHostCard]) {
        guard let hostId = store.remoteFolderPickerHostId else {
            if presentedRemoteFolderItem != nil {
                presentedRemoteFolderItem = nil
                sheetHostState?.releaseSlot(Self.remoteFolderPickerSlot)
            }
            return
        }
        // Fail-closed when the target host no longer exists so we never open or retain an empty uncloseable sheet.
        guard let host = hostsById[hostId] else {
            if presentedRemoteFolderItem != nil {
                presentedRemoteFolderItem = nil
                sheetHostState?.releaseSlot(Self.remoteFolderPickerSlot)
            }
            if sheetHostState?.isActiveHost ?? true {
                store.remoteFolderPickerHostId = nil
            }
            return
        }
        // Keep the existing owner window bound while open; focusing Window 2 must never steal or dismiss Window 1's sheet.
        if let sheetHostState {
            guard sheetHostState.claimSlotIfAvailable(Self.remoteFolderPickerSlot) else {
                return
            }
        }
        if presentedRemoteFolderItem?.id != host.hostId {
            presentedRemoteFolderItem = OrbitRemoteFolderPickerSheetItem(host: host)
        }
    }

    @ViewBuilder
    private func sidebarInlineFilterBar(
        navItems: [OrbitSidebarNavItem],
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        let trimmed = store.ui.sidebarFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            OrbitMacSidebarSearchField(
                text: Binding(
                    get: { store.ui.sidebarFilterQuery },
                    set: { next in
                        store.ui.sidebarFilterQuery = next
                        let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.isEmpty {
                            store.ui.sidebarKeyboardFocusedKey = nil
                        }
                    }
                ),
                placeholder: OrbitL10n.tr("Filter (@host:, @provider:)"),
                focusNonce: store.ui.sidebarFilterFocusNonce,
                onMoveUp: {
                    store.ui.sidebarKeyboardFocusedKey = OrbitMacSidebarPresentation.stepKeyboardFocusedKey(
                        currentKey: store.ui.sidebarKeyboardFocusedKey,
                        items: navItems,
                        delta: -1
                    )
                },
                onMoveDown: {
                    store.ui.sidebarKeyboardFocusedKey = OrbitMacSidebarPresentation.stepKeyboardFocusedKey(
                        currentKey: store.ui.sidebarKeyboardFocusedKey,
                        items: navItems,
                        delta: 1
                    )
                },
                onSubmit: { openInSplit in
                    let target: OrbitSidebarNavItem? = {
                        if let focused = store.ui.sidebarKeyboardFocusedKey,
                           let match = navItems.first(where: { $0.threadKey == focused }) {
                            return match
                        }
                        return navItems.first
                    }()
                    guard let target else { return }
                    if openInSplit && actionRouter.canOpenInPeerSplit(hostId: target.hostId, agentId: target.agentId) {
                        actionRouter.openInPeerSplit(hostId: target.hostId, agentId: target.agentId, title: target.title)
                    } else {
                        store.selectSession(hostId: target.hostId, agentId: target.agentId)
                    }
                    store.ui.isSidebarFilterOpen = false
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                },
                onCancel: {
                    if !store.ui.sidebarFilterQuery.isEmpty {
                        store.ui.sidebarFilterQuery = ""
                        store.ui.sidebarKeyboardFocusedKey = nil
                    } else {
                        store.ui.isSidebarFilterOpen = false
                        store.ui.sidebarKeyboardFocusedKey = nil
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 18)

            if !trimmed.isEmpty {
                Text("\(navItems.count)")
                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(navItems.isEmpty ? palette.warning : palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            }

            Button {
                if !store.ui.sidebarFilterQuery.isEmpty {
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                    store.ui.sidebarFilterFocusNonce &+= 1
                } else {
                    store.ui.isSidebarFilterOpen = false
                    store.ui.sidebarKeyboardFocusedKey = nil
                }
            } label: {
                Image(systemName: trimmed.isEmpty ? "xmark" : "xmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help(trimmed.isEmpty ? OrbitL10n.tr("Close filter (Esc)") : OrbitL10n.tr("Clear filter"))
        }
        .padding(.horizontal, 8)
        .frame(height: max(26, sizing.secondaryRowHeight))
        .background(
            RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                .fill(Color(nsColor: .tertiarySystemFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func flatRowView(
        _ row: OrbitSidebarFlatRow,
        sizing: OrbitMacNativeSidebarSizing,
        structuralIndex: OrbitMacSidebarStructuralIndex,
        palette: OrbitPalette
    ) -> some View {
        switch row {
        case let .attentionHeader(count):
            Button {
                store.openPersonalAgent()
            } label: {
                sectionHeader(
                    OrbitL10n.tr("Needs Attention"),
                    count: count,
                    accent: palette.warning,
                    sizing: sizing,
                    palette: palette
                )
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))
            .help(OrbitL10n.tr("Open Personal Agent triage"))

        case let .pinnedHeader(count):
            sectionHeader(
                OrbitL10n.tr("Pinned"),
                count: count,
                accent: nil,
                sizing: sizing,
                palette: palette
            )
            .padding(.top, structuralIndex.attentionItems.isEmpty ? 0 : 12)

        case let .projectsHeader(projectCount, hasFilterActive, anyProjectExpanded):
            let hasLeadingSection = !structuralIndex.attentionItems.isEmpty || !structuralIndex.pinnedItems.isEmpty
            OrbitMacSidebarProjectsHeaderView(
                store: store,
                projectIds: structuralIndex.projects.map(\.project.id),
                projectCount: projectCount,
                hasFilterActive: hasFilterActive,
                anyProjectExpanded: anyProjectExpanded,
                sizing: sizing,
                palette: palette,
                onOpenSettings: onOpenSettings
            )
            .padding(.top, hasLeadingSection ? 12 : 0)

        case .filterBanner:
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Showing active & unread"))
                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                    .foregroundStyle(palette.accentSky)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(OrbitL10n.tr("Reset")) {
                    store.setSidebarFilter(.all)
                }
                .buttonStyle(.plain)
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.sectionHeaderHeight)

        case let .projectHeader(model):
            let isRenaming: Bool = {
                if case let .project(pid, _, _, _) = store.ui.inlineRenameTarget {
                    return pid == model.projectId
                }
                return false
            }()
            OrbitMacProjectHeaderRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .inlineCreateGroup(_, hostId, projectRoot, moveAgentId):
            OrbitMacInlineCreateGroupRow(
                hostId: hostId,
                projectRoot: projectRoot,
                moveAgentId: moveAgentId,
                sizing: sizing,
                router: actionRouter
            )

        case let .workspaceHeader(model):
            let isRenaming: Bool = {
                if case let .workspace(hid, wid, _) = store.ui.inlineRenameTarget {
                    return hid == model.hostId && wid == model.workspaceId
                }
                return false
            }()
            OrbitMacWorkspaceHeaderRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .workspaceEmptyHint(projectId, workspaceId, allMembersPromoted):
            OrbitMacWorkspaceEmptyHintRow(
                projectId: projectId,
                workspaceId: workspaceId,
                allMembersPromoted: allMembersPromoted,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .conversation(model):
            let isRenaming: Bool = {
                if case let .conversation(hid, aid, _) = store.ui.inlineRenameTarget {
                    return hid == model.hostId && aid == model.agentId
                }
                return false
            }()
            OrbitMacConversationRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case .projectEmptyFiltered:
            HStack(spacing: 7) {
                Color.clear
                    .frame(width: 16, height: 16)
                Text(OrbitL10n.tr("No active or unread conversations"))
                    .font(.system(size: sizing.secondaryFontSize))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.secondaryRowHeight)

        case let .projectEmptyAction(_, hostId, primaryCwd):
            Button {
                onNewSession(hostId, primaryCwd)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "plus")
                        .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                        .foregroundStyle(palette.fgMuted.opacity(0.8))
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.tr("New Conversation"))
                        .font(.system(size: sizing.titleFontSize))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.rowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.rowCornerRadius))

        case let .projectShowMore(projectId, hiddenCount):
            Button {
                actionRouter.setProjectShowMore(projectId, expanded: true)
            } label: {
                HStack(spacing: 7) {
                    Color.clear
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.fmt("Show more (%d remaining)", hiddenCount))
                        .font(.system(size: sizing.secondaryFontSize))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.secondaryRowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))

        case let .projectShowLess(projectId):
            Button {
                actionRouter.setProjectShowMore(projectId, expanded: false)
            } label: {
                HStack(spacing: 7) {
                    Color.clear
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.tr("Show less"))
                        .font(.system(size: sizing.secondaryFontSize))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.secondaryRowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))

        case let .emptyProjects(hasFilterActive):
            Text(
                hasFilterActive
                    ? OrbitL10n.tr("No active or unread conversations")
                    : OrbitL10n.tr("No projects yet")
            )
            .font(.system(size: sizing.secondaryFontSize))
            .foregroundStyle(palette.fgFaint)
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .padding(.vertical, 6)

        case .emptyFilterResults:
            HStack(spacing: 8) {
                Text(OrbitL10n.tr("No matching conversations"))
                    .font(.system(size: sizing.secondaryFontSize))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(OrbitL10n.tr("Reset")) {
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                    store.ui.sidebarFilterFocusNonce &+= 1
                }
                .buttonStyle(.plain)
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .foregroundStyle(palette.accentSky)
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func sectionHeader(
        _ title: String,
        count: Int,
        accent: Color?,
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(accent ?? palette.fgMuted)
            Text("\(count)")
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .monospacedDigit()
                .foregroundStyle((accent ?? palette.fgFaint).opacity(0.85))
            Spacer()
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.sectionHeaderHeight)
    }
}
