import AppKit
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Multi-Tab Right Side Panel Workbench (`docs/design/side-panel.md` Parity)

/// Non-invalidating reference store for measured Inspector tab widths so per-pill
/// `GeometryReader` updates during resize/open animations NEVER invalidate `OrbitMacInspectorView.body`.
@MainActor
final class OrbitInspectorTabWidthStore {
    var widthsById: [String: CGFloat] = [:]

    func width(for tabId: String) -> CGFloat {
        max(24, widthsById[tabId] ?? 80)
    }
}

/// Observable visibility gate coordinated by `MainWorkspaceWindowController` so a collapsed
/// right Inspector split item renders `Color.clear` and tears down offscreen workbench subtrees.
@MainActor
@Observable
final class OrbitMacInspectorHostState {
    var isVisible: Bool = false
}

struct OrbitMacInspectorView: View {
    static let minSplitContainerWidth: CGFloat = 680
    static let minSplitPaneWidth: CGFloat = 320
    static let narrowHeaderCollapseThreshold: CGFloat = 380
    static let tabDragCoordinateSpaceName: String = "orbitInspectorTabStripSpace"

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var hostState: OrbitMacInspectorHostState? = nil
    var toolbarBridge: OrbitMacInspectorToolbarBridge? = nil
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State var tabDragSession: InspectorTabDragSession? = nil
    @State var tabDragEpoch: UInt64 = 0
    @State var tabDragInterruptMonitor = OrbitLiveSwapInterruptMonitor()
    @State var tabWidthStore = OrbitInspectorTabWidthStore()
    @State var pendingUnsavedCloseQueue: [PendingDirtyTabClose] = []
    @State var isSavingPendingDirtyTab: Bool = false
    /// Quantized width flags (updated strictly when crossing `380pt` or `560pt`) so 120Hz
    /// open animations and live divider drags never re-evaluate the entire Inspector body.
    @State var isNarrowHeader: Bool = false
    @State var canSplitTabs: Bool = true

    struct InspectorTabDragSession: Equatable {
        let tabId: String
        let fromIndex: Int
        var overIndex: Int
        var translationX: CGFloat
        let slots: [OrbitLiveSwapSlot]
        let orderedTabIds: [String]
        var isSettling: Bool = false
    }

    struct PendingDirtyTabClose: Identifiable, Equatable {
        var id: String { tab.id }
        let tab: OrbitSidePanelTab
        let unpinOnConfirm: Bool
        let unsplitOnConfirm: Bool
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let isOpen = hostState?.isVisible ?? store.sidePanel.isActiveScopeOpen
        if !isOpen {
            Color.clear
        } else {
            mountedBody
        }
    }

    @ViewBuilder
    private var mountedBody: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scopeKey = store.activeInspectorScope?.storageKey ?? "__draft__"
        let openTabs = store.sidePanel.tabs
        let activeTab = store.sidePanel.activeTab
        let secondaryTab = store.sidePanel.splitSecondaryTab
        let isLaunchpadVisible = openTabs.isEmpty
            || (store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false)
        let hasSplit = !isLaunchpadVisible
            && secondaryTab != nil
            && secondaryTab?.id != activeTab?.id
        let focusedTab = (hasSplit && store.workbench.focusedInspectorSlot == 1 ? secondaryTab : nil) ?? activeTab
        let activeTabScope = OrbitInspectorTabScopeContext.resolve(tab: focusedTab, store: store)

        OrbitInspectorFocusTrackingView(store: store, slot: nil) {
            VStack(spacing: 0) {
                // Tabs live natively in the unified 52pt macOS Liquid Glass `NSToolbar` when
                // mounted in `MainWorkspaceWindowController`; keep the compact fallback header
                // strictly for standalone test/preview containers without a toolbar bridge.
                if toolbarBridge == nil {
                    tabBarHeader(
                        palette: palette,
                        scopeKey: scopeKey,
                        openTabs: openTabs,
                        activeTab: activeTab,
                        secondaryTab: secondaryTab,
                        isLaunchpadVisible: isLaunchpadVisible
                    )

                    OrbitMacHairline()
                }

                if let pendingClose = pendingUnsavedCloseQueue.first {
                    dirtyCloseConfirmBanner(pendingClose, totalCount: pendingUnsavedCloseQueue.count, palette: palette)
                }

                GeometryReader { geometry in
                    let canRenderSplit = hasSplit && geometry.size.width >= Self.minSplitContainerWidth
                    if canRenderSplit, let secondaryTab {
                        let sashWidth: CGFloat = 7
                        let usableWidth = max(Self.minSplitPaneWidth * 2, geometry.size.width - sashWidth)
                        let minRatio = min(0.49, Double(Self.minSplitPaneWidth / usableWidth))
                        let maxRatio = max(0.51, Double((usableWidth - Self.minSplitPaneWidth) / usableWidth))
                        let clampedRatio = min(
                            maxRatio,
                            max(minRatio, OrbitSidePanelScopeModel.clampSplitRatio(store.sidePanel.splitRatio))
                        )
                        let primaryWidth = max(Self.minSplitPaneWidth, usableWidth * CGFloat(clampedRatio))
                        let secondaryWidth = max(Self.minSplitPaneWidth, usableWidth - primaryWidth)

                        HStack(spacing: 0) {
                            OrbitInspectorFocusTrackingView(store: store, slot: 0) {
                                primaryPaneContainer(
                                    activeTab: activeTab,
                                    isLaunchpadVisible: false,
                                    scopeKey: scopeKey,
                                    palette: palette
                                )
                            }
                            .frame(width: primaryWidth, height: geometry.size.height)

                            OrbitInspectorSplitSash(
                                axis: .horizontal,
                                ratio: Binding(
                                    get: { clampedRatio },
                                    set: { next in
                                        let bounded = min(maxRatio, max(minRatio, next))
                                        store.sidePanel.setSplitRatio(
                                            OrbitSidePanelScopeModel.clampSplitRatio(bounded),
                                            persistImmediately: true
                                        )
                                    }
                                ),
                                containerLength: usableWidth,
                                palette: palette,
                                minRatio: minRatio,
                                maxRatio: maxRatio,
                                defaultRatio: 0.5,
                                hitThickness: sashWidth,
                                tooltip: OrbitL10n.tr("Drag to resize split · Double-click to reset")
                            )
                            .frame(width: sashWidth, height: geometry.size.height)

                            OrbitInspectorFocusTrackingView(store: store, slot: 1) {
                                VStack(spacing: 0) {
                                    secondarySplitHeader(tab: secondaryTab, palette: palette)
                                    OrbitMacHairline()
                                    tabContent(for: secondaryTab, slot: 1, scopeKey: scopeKey, palette: palette)
                                }
                                .background(palette.canvas)
                            }
                            .frame(width: secondaryWidth, height: geometry.size.height)
                        }
                    } else {
                        let displayedTab: OrbitSidePanelTab? = (hasSplit && store.workbench.focusedInspectorSlot == 1)
                            ? secondaryTab
                            : activeTab
                        let displayedSlot: Int = (hasSplit && store.workbench.focusedInspectorSlot == 1) ? 1 : 0
                        OrbitInspectorFocusTrackingView(store: store, slot: displayedSlot) {
                            primaryPaneContainer(
                                activeTab: displayedTab,
                                isLaunchpadVisible: isLaunchpadVisible,
                                scopeKey: scopeKey,
                                palette: palette
                            )
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                }
                .background(palette.canvas)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas.ignoresSafeArea(.container, edges: .top))
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            syncWidthThresholds(geo.size.width)
                            bindToolbarBridge()
                        }
                        .onChange(of: geo.size.width) { _, nextWidth in
                            syncWidthThresholds(nextWidth)
                        }
                }
            )
        }
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .onChange(of: scopeKey) { _, _ in
            pendingUnsavedCloseQueue.removeAll()
            if tabDragSession != nil {
                tabDragSession = nil
            }
            tabDragInterruptMonitor.deactivate()
            if store.workbench.focusedInspectorSlot != 0 {
                store.workbench.focusedInspectorSlot = 0
            }
        }
        .onChange(of: hasSplit) { _, splitNow in
            if !splitNow && store.workbench.focusedInspectorSlot != 0 {
                store.workbench.focusedInspectorSlot = 0
            }
        }
        .onChange(of: store.workbench.inspectorCloseActiveTabNonce) { _, _ in
            if hasSplit,
               store.workbench.focusedInspectorSlot == 1,
               let splitTab = store.sidePanel.splitSecondaryTab {
                requestCloseWorkbenchTab(splitTab, unsplitOnConfirm: true)
            } else if let active = store.sidePanel.activeTab,
                      !(store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false) {
                requestCloseWorkbenchTab(active)
            } else if openTabs.isEmpty {
                onClose()
            }
        }
        .task(id: "\(activeTabScope.hostId)::\(activeTabScope.workspaceId ?? "")") {
            // Yield ~280ms so initial Inspector slide-open animation completes smoothly before
            // dispatching non-urgent workspace scripts / plugin catalog refreshes.
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            if let wsId = activeTabScope.workspaceId, !wsId.isEmpty {
                store.requestWorkspaceScripts(hostId: activeTabScope.hostId, workspaceId: wsId)
            }
            if !activeTabScope.hostId.isEmpty {
                await store.refreshInstalledPluginsForActiveHost(hostId: activeTabScope.hostId)
            }
        }
    }

    private func bindToolbarBridge() {
        guard let toolbarBridge else { return }
        toolbarBridge.onRequestCloseTab = { tab, unpin, unsplit in
            requestCloseWorkbenchTab(tab, unpinOnConfirm: unpin, unsplitOnConfirm: unsplit)
        }
        toolbarBridge.onCloseOtherTabs = { tabId in
            closeOtherTabsSafely(keepingId: tabId)
        }
        toolbarBridge.onCloseTabsToRight = { tabId in
            closeTabsToRightSafely(ofId: tabId)
        }
        toolbarBridge.onCloseAllUnpinned = {
            closeAllUnpinnedTabsSafely()
        }
        toolbarBridge.onToggleSplitPane = {
            toggleSplitPane(
                openTabs: store.sidePanel.tabs,
                activeTab: store.sidePanel.activeTab,
                secondaryTab: store.sidePanel.splitSecondaryTab
            )
        }
    }

    private func syncWidthThresholds(_ width: CGFloat) {
        guard width > 0 else { return }
        let nextNarrow = width < Self.narrowHeaderCollapseThreshold
        if isNarrowHeader != nextNarrow {
            isNarrowHeader = nextNarrow
        }
        let nextCanSplit = width >= Self.minSplitContainerWidth
        if canSplitTabs != nextCanSplit {
            canSplitTabs = nextCanSplit
        }
    }

    // MARK: - Non-Blocking Queued Dirty-File Close Guard (`P1-INSP-02`, `P3-MAC-INSP-01`)

    @ViewBuilder
    private func dirtyCloseConfirmBanner(
        _ pending: PendingDirtyTabClose,
        totalCount: Int,
        palette: OrbitPalette
    ) -> some View {
        let filename = OrbitPathLogic.basename(pending.tab.targetId ?? pending.tab.title)
        let message: String = totalCount > 1
            ? OrbitL10n.fmt("Save changes to \"%@\"? (%d unsaved tabs remaining)", filename, totalCount)
            : OrbitL10n.fmt("Save changes to \"%@\"?", filename)

        OrbitInspectorInlineConfirmBar(
            message: message,
            confirmTitle: isSavingPendingDirtyTab ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save & Close"),
            secondaryActionTitle: OrbitL10n.tr("Discard"),
            cancelTitle: OrbitL10n.tr("Cancel"),
            isDestructive: false,
            isSecondaryDestructive: true,
            palette: palette,
            onSecondaryAction: {
                guard !isSavingPendingDirtyTab else { return }
                discardAndFinalizePendingClose(pending)
            },
            onConfirm: {
                guard !isSavingPendingDirtyTab else { return }
                saveAndFinalizePendingClose(pending)
            },
            onCancel: {
                guard !isSavingPendingDirtyTab else { return }
                pendingUnsavedCloseQueue.removeAll()
            }
        )
    }

    // MARK: - Top Tab Strip (Subscription-Isolated Leaf Pills + Responsive Narrow Collapse)

    @ViewBuilder
    private func tabBarHeader(
        palette: OrbitPalette,
        scopeKey: String,
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?,
        isLaunchpadVisible: Bool
    ) -> some View {
        let canSplitAtCurrentWidth = canSplitTabs

        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if openTabs.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(OrbitL10n.tr("Launchpad"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(palette.activeRowFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            ForEach(Array(openTabs.enumerated()), id: \.element.id) { idx, tab in
                                let isDragged = tabDragSession?.tabId == tab.id
                                let isSettling = isDragged && (tabDragSession?.isSettling == true)
                                let tabOffsetX: CGFloat = {
                                    guard let session = tabDragSession else { return 0 }
                                    if session.tabId == tab.id {
                                        return session.translationX
                                    }
                                    return OrbitLiveSwapMath.neighborOffset(
                                        index: idx,
                                        fromIndex: session.fromIndex,
                                        overIndex: session.overIndex,
                                        slots: session.slots
                                    )
                                }()

                                tabPill(
                                    tab: tab,
                                    isSelected: !isLaunchpadVisible && activeTab?.id == tab.id,
                                    isSplit: secondaryTab?.id == tab.id,
                                    isUnseen: store.sidePanel.unseenTabIDs.contains(tab.id),
                                    openTabCount: openTabs.count,
                                    scopeKey: scopeKey,
                                    palette: palette,
                                    openTabs: openTabs,
                                    isDragged: isDragged,
                                    isSettling: isSettling
                                )
                                .id(tab.id)
                                .offset(x: tabOffsetX)
                                .zIndex(isDragged ? 10 : 0)
                                .animation(
                                    isDragged
                                        ? nil
                                        : OrbitMotion.resolve(
                                            OrbitLiveSwapMath.neighborSpring,
                                            reduceMotion: reduceMotion
                                        ),
                                    value: tabDragSession?.overIndex
                                )
                            }
                        }
                    }
                    .coordinateSpace(name: Self.tabDragCoordinateSpaceName)
                    .padding(.vertical, 1)
                }
                .onChange(of: tabDragSession != nil) { _, isDraggingNow in
                    if isDraggingNow {
                        tabDragInterruptMonitor.activate {
                            rollbackActiveTabDrag()
                        }
                    } else {
                        tabDragInterruptMonitor.deactivate()
                    }
                }
                .onChange(of: scopeKey) { _, _ in
                    cancelTabDragImmediately()
                }
                .onChange(of: openTabs.map(\.id)) { _, nextIds in
                    if let session = tabDragSession, Set(session.orderedTabIds) != Set(nextIds) {
                        cancelTabDragImmediately()
                    }
                }
                .onDisappear {
                    cancelTabDragImmediately()
                }
                .onAppear {
                    if let currentId = activeTab?.id, !isLaunchpadVisible {
                        proxy.scrollTo(currentId, anchor: .center)
                    }
                }
                .onChange(of: activeTab?.id) { _, newId in
                    guard let newId, !isLaunchpadVisible else { return }
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        proxy.scrollTo(newId, anchor: .center)
                    }
                }
                .onChange(of: openTabs.count) { _, _ in
                    guard let currentId = store.sidePanel.activeTab?.id,
                          !(store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false) else {
                        return
                    }
                    DispatchQueue.main.async {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            proxy.scrollTo(currentId, anchor: .trailing)
                        }
                    }
                }
                .onChange(of: isLaunchpadVisible) { _, launchpadNow in
                    guard !launchpadNow, let currentId = activeTab?.id else { return }
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        proxy.scrollTo(currentId, anchor: .center)
                    }
                }
            }

            Spacer(minLength: 4)

            if openTabs.count >= 4 {
                Menu {
                    ForEach(openTabs) { tab in
                        Button {
                            store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                            store.sidePanel.selectTab(id: tab.id)
                        } label: {
                            HStack {
                                Label(
                                    tab.isPinned ? "\(tab.title) ★" : tab.title,
                                    systemImage: Self.iconName(for: tab)
                                )
                                if !isLaunchpadVisible && activeTab?.id == tab.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button(OrbitL10n.tr("Close All Unpinned Tabs")) {
                        closeAllUnpinnedTabsSafely()
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text("\(openTabs.count)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("All Open Tabs"))
            }

            if isNarrowHeader {
                OrbitInspectorNarrowHeaderOverflowButton(
                    store: store,
                    preferences: preferences,
                    openTabs: openTabs,
                    activeTab: activeTab,
                    secondaryTab: secondaryTab,
                    canSplitAtCurrentWidth: canSplitAtCurrentWidth,
                    palette: palette
                ) {
                    toggleSplitPane(openTabs: openTabs, activeTab: activeTab, secondaryTab: secondaryTab)
                }
            } else {
                // Conditional Workspace Services & Plugins popovers (0pt when empty!)
                OrbitInspectorServicesHeaderButton(store: store, preferences: preferences)
                OrbitInspectorPluginsHeaderButton(store: store)

                if openTabs.count > 1 && (secondaryTab != nil || canSplitAtCurrentWidth) {
                    OrbitMacGhostActionButton(isActive: secondaryTab != nil, horizontalPadding: 0, minSize: CGSize(width: 22, height: 22)) {
                        toggleSplitPane(openTabs: openTabs, activeTab: activeTab, secondaryTab: secondaryTab)
                    } label: { isHovered in
                        Image(systemName: secondaryTab != nil ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(secondaryTab != nil || isHovered ? palette.fgPrimary : palette.fgMuted)
                    }
                    .help(secondaryTab != nil ? OrbitL10n.tr("Close Split Pane") : OrbitL10n.tr("Split Active Tab (⌥-Click Tab)"))
                }
            }

            HStack(spacing: 1) {
                OrbitMacGhostActionButton(isActive: isLaunchpadVisible, horizontalPadding: 0, minSize: CGSize(width: 22, height: 22)) {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        let next = !(store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false)
                        store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = openTabs.isEmpty ? true : next
                    }
                } label: { isHovered in
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isLaunchpadVisible || isHovered ? palette.fgPrimary : palette.fgMuted)
                }
                .orbitKbdTooltip(OrbitL10n.tr("New Tab Launchpad"), shortcut: "⌘T")

                OrbitInspectorCatalogMenuView(
                    store: store,
                    scopeKey: scopeKey,
                    hasSecondaryTab: secondaryTab != nil,
                    palette: palette
                )
            }

            OrbitMacGhostActionButton(horizontalPadding: 0, minSize: CGSize(width: 22, height: 22)) {
                onClose()
            } label: { isHovered in
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
            }
            .orbitKbdTooltip(OrbitL10n.tr("Close Side Panel"), shortcut: "⌘\\")
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func tabPill(
        tab: OrbitSidePanelTab,
        isSelected: Bool,
        isSplit: Bool,
        isUnseen: Bool,
        openTabCount: Int,
        scopeKey: String,
        palette: OrbitPalette,
        openTabs: [OrbitSidePanelTab],
        isDragged: Bool,
        isSettling: Bool
    ) -> some View {
        let canDragTab = openTabs.count > 1

        OrbitInspectorCompactTabPill(
            isSelected: isSelected,
            isSplit: isSplit,
            isPinned: tab.isPinned,
            palette: palette
        ) { isHovered in
            HStack(spacing: 4) {
                Button {
                    guard tabDragSession == nil else { return }
                    let optionHeld = NSEvent.modifierFlags.contains(.option)
                    if optionHeld && openTabCount > 1 {
                        store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                        if isSplit {
                            store.sidePanel.setSplitSecondaryTab(id: nil)
                            store.workbench.focusedInspectorSlot = 0
                        } else if !isSelected {
                            store.sidePanel.setSplitSecondaryTab(id: tab.id)
                            store.workbench.focusedInspectorSlot = 1
                        } else {
                            store.sidePanel.setSplitSecondaryTab(id: nil)
                        }
                    } else {
                        store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                        store.sidePanel.selectTab(id: tab.id)
                        store.workbench.focusedInspectorSlot = 0
                    }
                    store.workbench.isInspectorFocused = true
                } label: {
                    HStack(spacing: 4) {
                        if tab.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        if tab.kind == .subagent || tab.kind == .peerSplit {
                            OrbitInspectorTabAvatarView(store: store, tab: tab)
                        } else {
                            Image(systemName: Self.iconName(for: tab))
                                .font(.system(size: 11, weight: .medium))
                        }
                        Text(tab.title)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 168, alignment: .leading)

                        OrbitInspectorTabDirtyDotView(
                            store: store,
                            tab: tab,
                            isUnseen: isUnseen,
                            palette: palette
                        )

                        if tab.kind == .artifacts {
                            OrbitInspectorArtifactCountPill(store: store, tab: tab, palette: palette)
                        }

                        if isSplit {
                            Image(systemName: "rectangle.split.2x1")
                                .font(.system(size: 9))
                                .foregroundStyle(palette.fgSecondary)
                        }
                    }
                    .foregroundStyle(isSelected || isHovered ? palette.fgPrimary : palette.fgMuted)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .help(tab.title)

                if !tab.isPinned {
                    let showClose = isSelected || isHovered
                    Button {
                        requestCloseWorkbenchTab(tab)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(isHovered ? palette.fgSecondary : palette.fgFaint)
                            .frame(width: 14, height: 14)
                            .contentShape(Circle())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .opacity(showClose ? 1 : 0)
                    .allowsHitTesting(showClose)
                    .accessibilityHidden(!showClose)
                }
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { tabWidthStore.widthsById[tab.id] = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in tabWidthStore.widthsById[tab.id] = w }
            }
        )
        .orbitLiveSwapLiftSurface(
            isDragged: isDragged,
            isSettling: isSettling,
            cornerRadius: 6,
            palette: palette
        )
        .orbitGrabCursor(enabled: canDragTab, isDragging: isDragged && !isSettling)
        .overlay(
            OrbitMiddleClickCatcher {
                if !tab.isPinned && tabDragSession == nil {
                    requestCloseWorkbenchTab(tab)
                }
            }
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: OrbitLiveSwapMath.dragThresholdPt, coordinateSpace: .named(Self.tabDragCoordinateSpaceName))
                .onChanged { value in
                    guard canDragTab else { return }
                    handleTabDragChanged(tabId: tab.id, rawTranslationX: value.translation.width, openTabs: openTabs)
                }
                .onEnded { value in
                    guard canDragTab else { return }
                    handleTabDragEnded(tabId: tab.id, rawTranslationX: value.translation.width)
                }
        )
        .contextMenu {
            Button(tab.isPinned ? OrbitL10n.tr("Unpin Tab") : OrbitL10n.tr("Pin Tab")) {
                store.sidePanel.togglePinTab(id: tab.id)
            }
            if openTabCount > 1 && !isSelected {
                Button(isSplit ? OrbitL10n.tr("Unsplit Tab") : OrbitL10n.tr("Open in Split Pane (⌥-Click)")) {
                    store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                    store.sidePanel.setSplitSecondaryTab(id: isSplit ? nil : tab.id)
                    store.workbench.focusedInspectorSlot = isSplit ? 0 : 1
                }
            }
            Divider()
            Button(OrbitL10n.tr("Close Tab")) {
                requestCloseWorkbenchTab(tab, unpinOnConfirm: tab.isPinned)
            }
            if openTabCount > 1 {
                Button(OrbitL10n.tr("Close Other Tabs")) {
                    closeOtherTabsSafely(keepingId: tab.id)
                }
                Button(OrbitL10n.tr("Close Tabs to the Right")) {
                    closeTabsToRightSafely(ofId: tab.id)
                }
                Button(OrbitL10n.tr("Close All Unpinned Tabs")) {
                    closeAllUnpinnedTabsSafely()
                }
            }
            if tab.kind == .fileViewer, let path = tab.targetId, !path.isEmpty {
                Divider()
                Button(OrbitL10n.tr("Copy Relative Path")) {
                    let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
                    let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
                        path,
                        cwd: scope.validCwd,
                        allowLocalSymlinkResolution: scope.isLocalHost
                    )
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(rel.isEmpty ? path : rel, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied relative path"), style: .info)
                }
                if let localFinderPath = OrbitInspectorTabScopeContext.localFilesystemPath(for: path, tab: tab, store: store) {
                    Button(OrbitL10n.tr("Reveal in Finder")) {
                        _ = OrbitExternalEditorService.revealInFinder(localFinderPath)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func primaryPaneContainer(
        activeTab: OrbitSidePanelTab?,
        isLaunchpadVisible: Bool,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        if isLaunchpadVisible {
            OrbitMacSidePanelLaunchpadView(
                store: store,
                preferences: preferences,
                tab: activeTab,
                paneSlot: 0,
                onDismissLaunchpad: {
                    store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                }
            )
        } else {
            tabContent(for: activeTab, slot: 0, scopeKey: scopeKey, palette: palette)
        }
    }

    @ViewBuilder
    private func secondarySplitHeader(tab: OrbitSidePanelTab, palette: OrbitPalette) -> some View {
        let isFocusedSlot = store.workbench.focusedInspectorSlot == 1
        HStack(spacing: 6) {
            Capsule()
                .fill(isFocusedSlot ? palette.accentSky : palette.fgFaint.opacity(0.35))
                .frame(width: isFocusedSlot ? 10 : 5, height: 4)
            if tab.kind == .subagent || tab.kind == .peerSplit {
                OrbitInspectorTabAvatarView(store: store, tab: tab)
            } else {
                Image(systemName: Self.iconName(for: tab))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isFocusedSlot ? palette.fgSecondary : palette.fgMuted)
            }
            Text(tab.title)
                .font(.system(size: 11.5, weight: isFocusedSlot ? .semibold : .medium))
                .foregroundStyle(isFocusedSlot ? palette.fgPrimary : palette.fgSecondary)
                .lineLimit(1)
            Spacer()
            OrbitInspectorIconButton(
                systemName: "arrow.left.arrow.right",
                palette: palette,
                size: 20,
                iconSize: 10.5,
                tooltip: OrbitL10n.tr("Swap Primary & Secondary Panes")
            ) {
                let previousPrimary = store.sidePanel.activeTab?.id
                store.sidePanel.selectTab(id: tab.id)
                if let previousPrimary, previousPrimary != tab.id {
                    store.sidePanel.setSplitSecondaryTab(id: previousPrimary)
                }
            }

            OrbitInspectorIconButton(
                systemName: "xmark",
                palette: palette,
                size: 20,
                iconSize: 10.5,
                tooltip: OrbitL10n.tr("Close Split Pane")
            ) {
                store.sidePanel.setSplitSecondaryTab(id: nil)
                store.workbench.focusedInspectorSlot = 0
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(palette.canvas)
    }

    // MARK: - Strict Per-Tab & Per-Slot Workbench Content Router (`P1-INSP-02`)

    @ViewBuilder
    private func tabContent(
        for tab: OrbitSidePanelTab?,
        slot: Int,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        let tabIdentity = "\(scopeKey)::\(slot)::\(tab?.id ?? "overview")"
        switch tab?.kind ?? .overview {
        case .overview:
            OrbitInspectorOverviewPaneView(store: store, tab: tab, palette: palette)
                .id(tabIdentity)
        case .review:
            OrbitMacReviewWorkbenchView(
                store: store,
                preferences: preferences,
                tab: tab,
                paneSlot: slot,
                initialSelectedPath: tab?.targetId
            )
            .id(tabIdentity)
        case .files:
            OrbitMacFilesExplorerView(
                store: store,
                preferences: preferences,
                tab: tab,
                paneSlot: slot
            )
            .id(tabIdentity)
        case .fileViewer:
            if let path = tab?.targetId, !path.isEmpty {
                OrbitMacCodeEditorView(
                    store: store,
                    preferences: preferences,
                    path: path,
                    focusLine: tab?.focusLine,
                    focusEndLine: tab?.focusEndLine,
                    focusColumn: tab?.focusColumn,
                    focusNonce: tab?.focusNonce ?? 0,
                    tab: tab,
                    paneSlot: slot
                )
                .id(tabIdentity)
            } else {
                OrbitMacFilesExplorerView(
                    store: store,
                    preferences: preferences,
                    tab: tab,
                    paneSlot: slot
                )
                .id(tabIdentity)
            }
        case .terminal:
            // Backed by OrbitTerminalSurfaceRegistry so live PTY NSView never reloads on tab switch.
            OrbitMacTerminalWorkbenchView(
                store: store,
                preferences: preferences,
                terminalId: tab?.targetId,
                tab: tab,
                paneSlot: slot
            )
        case .subagent:
            OrbitMacSubagentWorkbenchView(
                store: store,
                preferences: preferences,
                targetAgentId: tab?.targetId,
                providerSubagentId: tab?.providerSubagentId,
                parentAgentId: tab?.parentAgentId,
                tab: tab,
                paneSlot: slot
            )
            .id(tabIdentity)
        case .peerSplit:
            OrbitMacPeerSplitWorkbenchView(
                store: store,
                preferences: preferences,
                targetAgentId: tab?.targetId,
                tab: tab,
                paneSlot: slot
            )
            .id(tabIdentity)
        case .sideQuestion:
            OrbitMacSideQuestionWorkbenchView(
                store: store,
                preferences: preferences,
                threadKey: tab?.threadKey,
                tab: tab,
                paneSlot: slot
            )
            .id(tabIdentity)
        case .board:
            OrbitMacWorkspaceBoardWorkbenchView(
                store: store,
                preferences: preferences,
                tab: tab,
                paneSlot: slot
            )
            .id(tabIdentity)
        case .scripts:
            OrbitMacScriptsWorkbenchView(
                store: store,
                preferences: preferences,
                tab: tab,
                paneSlot: slot
            )
            .id(tabIdentity)
        case .artifacts:
            OrbitMacArtifactsWorkbenchView(
                store: store,
                preferences: preferences,
                initialArtifactId: tab?.targetId,
                tab: tab,
                paneSlot: slot
            )
            .id(tabIdentity)
        case .browser:
            // Backed by OrbitMacBrowserSurfaceRegistry so WKWebView DOM never reloads on tab switch.
            OrbitMacBrowserWorkbenchView(
                store: store,
                preferences: preferences,
                initialUrl: tab?.targetId,
                tabId: tab?.id ?? "browser",
                isVisible: true,
                tab: tab,
                paneSlot: slot
            )
        }
    }

    private func handleTabDragChanged(
        tabId: String,
        rawTranslationX: CGFloat,
        openTabs: [OrbitSidePanelTab]
    ) {
        if var active = tabDragSession {
            guard active.tabId == tabId, !active.isSettling else { return }
            let clamped = OrbitLiveSwapMath.clampDelta(rawTranslationX, fromIndex: active.fromIndex, slots: active.slots)
            active.translationX = clamped
            active.overIndex = OrbitLiveSwapMath.targetIndex(fromIndex: active.fromIndex, delta: clamped, slots: active.slots)
            tabDragSession = active
            return
        }
        guard openTabs.count > 1,
              let fromIdx = openTabs.firstIndex(where: { $0.id == tabId }) else {
            return
        }
        tabDragEpoch &+= 1
        let slots = OrbitLiveSwapMath.variableSlots(
            openTabs.map { ($0.id, tabWidthStore.width(for: $0.id)) },
            spacing: 4
        )
        let clamped = OrbitLiveSwapMath.clampDelta(rawTranslationX, fromIndex: fromIdx, slots: slots)
        let overIdx = OrbitLiveSwapMath.targetIndex(fromIndex: fromIdx, delta: clamped, slots: slots)
        tabDragSession = InspectorTabDragSession(
            tabId: tabId,
            fromIndex: fromIdx,
            overIndex: overIdx,
            translationX: clamped,
            slots: slots,
            orderedTabIds: openTabs.map(\.id),
            isSettling: false
        )
    }

    private func handleTabDragEnded(tabId: String, rawTranslationX: CGFloat) {
        guard var current = tabDragSession, current.tabId == tabId, !current.isSettling else { return }
        let clamped = OrbitLiveSwapMath.clampDelta(rawTranslationX, fromIndex: current.fromIndex, slots: current.slots)
        let targetIdx = OrbitLiveSwapMath.targetIndex(fromIndex: current.fromIndex, delta: clamped, slots: current.slots)
        current.overIndex = targetIdx

        let epoch = tabDragEpoch &+ 1
        tabDragEpoch = epoch
        let finalize: @MainActor () -> Void = {
            guard tabDragEpoch == epoch else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                tabDragSession = nil
            }
            if targetIdx != current.fromIndex,
               current.orderedTabIds.indices.contains(targetIdx) {
                store.sidePanel.reorderTabs(
                    sourceId: current.tabId,
                    targetId: current.orderedTabIds[targetIdx],
                    insertAfter: targetIdx > current.fromIndex
                )
            }
        }

        if targetIdx == current.fromIndex {
            rollbackActiveTabDrag()
            return
        }
        if reduceMotion {
            finalize()
            return
        }
        current.translationX = OrbitLiveSwapMath.settleDelta(
            fromIndex: current.fromIndex,
            targetIndex: targetIdx,
            slots: current.slots
        )
        current.isSettling = true
        withAnimation(.easeOut(duration: OrbitLiveSwapMath.settleDuration), completionCriteria: .removed) {
            tabDragSession = current
        } completion: {
            MainActor.assumeIsolated {
                finalize()
            }
        }
    }

    private func rollbackActiveTabDrag() {
        guard var current = tabDragSession, !current.isSettling else { return }
        let epoch = tabDragEpoch &+ 1
        tabDragEpoch = epoch
        if reduceMotion {
            tabDragSession = nil
            return
        }
        current.overIndex = current.fromIndex
        current.translationX = 0
        current.isSettling = true
        withAnimation(.easeOut(duration: OrbitLiveSwapMath.rollbackDuration), completionCriteria: .removed) {
            tabDragSession = current
        } completion: {
            MainActor.assumeIsolated {
                guard tabDragEpoch == epoch else { return }
                tabDragSession = nil
            }
        }
    }

    private func cancelTabDragImmediately() {
        tabDragEpoch &+= 1
        tabDragInterruptMonitor.deactivate()
        tabDragSession = nil
    }

    static func iconName(for kind: OrbitSidePanelTabKind) -> String {
        switch kind {
        case .overview: return "list.bullet"
        case .review: return "plus.forwardslash.minus"
        case .files: return "folder"
        case .fileViewer: return "doc.text"
        case .terminal: return "terminal"
        case .subagent, .peerSplit: return "person.2"
        case .sideQuestion: return "text.bubble"
        case .board: return "note.text"
        case .scripts: return "play.circle"
        case .artifacts: return "square.stack"
        case .browser: return "globe"
        }
    }

    static func iconName(for tab: OrbitSidePanelTab) -> String {
        if tab.kind == .fileViewer, let path = tab.targetId, !path.isEmpty {
            return OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path))
        }
        return iconName(for: tab.kind)
    }
}
