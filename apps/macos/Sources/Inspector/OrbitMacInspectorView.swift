import AppKit
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Multi-Tab Right Side Panel Workbench (`docs/design/side-panel.md` Parity)

/// Observable visibility gate coordinated by `MainWorkspaceWindowController` so a collapsed
/// right Inspector split item renders `Color.clear` and tears down offscreen workbench subtrees.
@MainActor
@Observable
final class OrbitMacInspectorHostState {
    var isVisible: Bool = false
}

struct OrbitMacInspectorView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var hostState: OrbitMacInspectorHostState? = nil
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var draggedTabId: String?
    @State private var dropTargetTabId: String?
    @State private var dropInsertAfter: Bool = true
    @State private var tabWidthsById: [String: CGFloat] = [:]
    @State private var pendingUnsavedCloseQueue: [PendingDirtyTabClose] = []
    @State private var isSavingPendingDirtyTab: Bool = false

    private struct PendingDirtyTabClose: Identifiable, Equatable {
        var id: String { tab.id }
        let tab: OrbitSidePanelTab
        let unpinOnConfirm: Bool
        let unsplitOnConfirm: Bool
    }

    var body: some View {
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

        OrbitInspectorFocusTrackingView(store: store, slot: nil) {
            VStack(spacing: 0) {
                tabBarHeader(
                    palette: palette,
                    scopeKey: scopeKey,
                    openTabs: openTabs,
                    activeTab: activeTab,
                    secondaryTab: secondaryTab,
                    isLaunchpadVisible: isLaunchpadVisible
                )

                OrbitMacHairline()

                if let pendingClose = pendingUnsavedCloseQueue.first {
                    dirtyCloseConfirmBanner(pendingClose, totalCount: pendingUnsavedCloseQueue.count, palette: palette)
                }

                GeometryReader { geometry in
                    if hasSplit, let secondaryTab {
                        let ratio = OrbitSidePanelScopeModel.clampSplitRatio(store.sidePanel.splitRatio)
                        let sashWidth: CGFloat = 7
                        let usableWidth = max(120, geometry.size.width - sashWidth)
                        let primaryWidth = usableWidth * CGFloat(ratio)
                        let secondaryWidth = max(60, usableWidth - primaryWidth)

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
                                    get: { OrbitSidePanelScopeModel.clampSplitRatio(store.sidePanel.splitRatio) },
                                    set: { next in
                                        store.sidePanel.setSplitRatio(
                                            OrbitSidePanelScopeModel.clampSplitRatio(next),
                                            persistImmediately: true
                                        )
                                    }
                                ),
                                containerLength: usableWidth,
                                palette: palette,
                                minRatio: 0.2,
                                maxRatio: 0.8,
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
                                .background(palette.drawer)
                            }
                            .frame(width: secondaryWidth, height: geometry.size.height)
                        }
                    } else {
                        OrbitInspectorFocusTrackingView(store: store, slot: 0) {
                            primaryPaneContainer(
                                activeTab: activeTab,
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
        }
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .onChange(of: scopeKey) { _, _ in
            pendingUnsavedCloseQueue.removeAll()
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
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeWorkspaceId ?? "")") {
            let scope = OrbitInspectorTabScopeContext.resolve(tab: store.sidePanel.activeTab, store: store)
            if let wsId = scope.workspaceId, !wsId.isEmpty {
                store.requestWorkspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            } else {
                await store.refreshWorkspaceScripts()
            }
            await store.refreshInstalledPluginsForActiveHost()
        }
    }

    // MARK: - Non-Blocking Queued Dirty-File Close Guard (`P1-INSP-02`)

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

    // MARK: - Top Tab Strip (Subscription-Isolated Leaf Pills + Accurate `DropDelegate`)

    @ViewBuilder
    private func tabBarHeader(
        palette: OrbitPalette,
        scopeKey: String,
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?,
        isLaunchpadVisible: Bool
    ) -> some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        if openTabs.isEmpty {
                            HStack(spacing: 5) {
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
                            ForEach(openTabs) { tab in
                                tabPill(
                                    tab: tab,
                                    isSelected: !isLaunchpadVisible && activeTab?.id == tab.id,
                                    isSplit: secondaryTab?.id == tab.id,
                                    isUnseen: store.sidePanel.unseenTabIDs.contains(tab.id),
                                    openTabCount: openTabs.count,
                                    scopeKey: scopeKey,
                                    palette: palette
                                )
                                .id(tab.id)
                            }
                        }
                    }
                    .padding(.vertical, 1)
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
                    .padding(.horizontal, 5)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("All Open Tabs"))
            }

            // Conditional Workspace Services & Plugins popovers (0pt when empty!)
            OrbitInspectorServicesHeaderButton(store: store, preferences: preferences)
            OrbitInspectorPluginsHeaderButton(store: store)

            if openTabs.count > 1 {
                OrbitMacGhostActionButton(isActive: secondaryTab != nil, horizontalPadding: 0, minSize: CGSize(width: 22, height: 22)) {
                    toggleSplitPane(openTabs: openTabs, activeTab: activeTab, secondaryTab: secondaryTab)
                } label: { isHovered in
                    Image(systemName: secondaryTab != nil ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(secondaryTab != nil || isHovered ? palette.fgPrimary : palette.fgMuted)
                }
                .help(secondaryTab != nil ? OrbitL10n.tr("Close Split Pane") : OrbitL10n.tr("Split Active Tab (⌥-Click Tab)"))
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
        palette: OrbitPalette
    ) -> some View {
        let isDropTarget = dropTargetTabId == tab.id && draggedTabId != tab.id

        OrbitInspectorCompactTabPill(
            isSelected: isSelected,
            isSplit: isSplit,
            isPinned: tab.isPinned,
            palette: palette
        ) { isHovered in
            HStack(spacing: 4) {
                Button {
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
                .orbitPointingHandCursor()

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
                    .orbitPointingHandCursor()
                    .opacity(showClose ? 1 : 0)
                    .allowsHitTesting(showClose)
                    .accessibilityHidden(!showClose)
                }
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { tabWidthsById[tab.id] = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in tabWidthsById[tab.id] = w }
            }
        )
        .overlay(alignment: dropInsertAfter ? .trailing : .leading) {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(palette.link)
                    .frame(width: 2.5, height: 18)
                    .offset(x: dropInsertAfter ? 2 : -2)
            }
        }
        .overlay(
            OrbitMiddleClickCatcher {
                if !tab.isPinned {
                    requestCloseWorkbenchTab(tab)
                }
            }
        )
        .onDrag {
            draggedTabId = tab.id
            return NSItemProvider(object: tab.id as NSString)
        } preview: {
            HStack(spacing: 5) {
                Image(systemName: Self.iconName(for: tab))
                    .font(.system(size: 11))
                Text(tab.title)
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .onDrop(
            of: [.plainText, .utf8PlainText, .text],
            delegate: OrbitInspectorTabDropDelegate(
                targetTabId: tab.id,
                tabWidth: max(24, tabWidthsById[tab.id] ?? 80),
                draggedTabId: $draggedTabId,
                dropTargetTabId: $dropTargetTabId,
                dropInsertAfter: $dropInsertAfter,
                onReorder: { sourceId, targetId, insertAfter in
                    store.sidePanel.reorderTabs(sourceId: sourceId, targetId: targetId, insertAfter: insertAfter)
                }
            )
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
                    let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(path, cwd: scope.validCwd)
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
            Circle()
                .fill(isFocusedSlot ? palette.fgSecondary : palette.fgFaint.opacity(0.45))
                .frame(width: 5, height: 5)
            Image(systemName: Self.iconName(for: tab))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.fgMuted)
            Text(tab.title)
                .font(.system(size: 11, weight: isFocusedSlot ? .semibold : .medium))
                .foregroundStyle(isFocusedSlot ? palette.fgPrimary : palette.fgSecondary)
                .lineLimit(1)
            Spacer()
            OrbitInspectorIconButton(
                systemName: "arrow.left.arrow.right",
                palette: palette,
                size: 20,
                iconSize: 10,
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
                iconSize: 10,
                tooltip: OrbitL10n.tr("Close Split Pane")
            ) {
                store.sidePanel.setSplitSecondaryTab(id: nil)
                store.workbench.focusedInspectorSlot = 0
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(palette.drawer)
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
            overviewPane(tab: tab, palette: palette)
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

    // MARK: - Scoped Session Overview Pane

    @ViewBuilder
    private func overviewPane(tab: OrbitSidePanelTab?, palette: OrbitPalette) -> some View {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let hostId = scope.hostId
        let agentId = scope.agentId
        let hostDetail = store.fleet.hostDetailsById[hostId]
        let stageStore = (!hostId.isEmpty && !agentId.isEmpty)
            ? store.stagePool.existingStore(for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId))
            : store.activeStageStore
        let scopedAgent = (!agentId.isEmpty
            ? hostDetail?.agents.first(where: { $0.agentId == agentId })
            : nil) ?? stageStore?.agentCard
        let insights = stageStore?.insights
        let diffs = stageStore?.sessionTurnDiffs ?? []
        let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
        let subagents = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: hostId,
            parentAgentId: agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: insights?.subagents ?? [],
            archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
            backgroundTasks: insights?.backgroundTasks ?? []
        )
        let activeGoal = OrbitMacStageOverviewLogic.activeGoal(for: agentId, in: hostDetail)
        let armedTimers = OrbitMacStageOverviewLogic.armedTimers(for: agentId, in: hostDetail)
        let artifacts = store.artifacts(hostId: hostId, workspaceId: scope.workspaceId)
        let reviewBranch = store.gitReview(hostId: hostId, cwd: scope.validCwd, staged: false)?.branch
            ?? scopedAgent?.worktreeBranch

        VStack(spacing: 0) {
            OrbitInspectorPaneHeader(palette: palette) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Overview"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if let branch = reviewBranch, !branch.isEmpty {
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                        .lineLimit(1)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let agent = scopedAgent {
                        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 7) {
                                    OrbitProviderIcon(provider: agent.provider, size: 15)
                                    Text(agent.title.isEmpty ? agent.agentId : agent.title)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if agent.isRunningOrAsync {
                                        Circle()
                                            .fill(palette.direct)
                                            .frame(width: 6, height: 6)
                                    }
                                }
                                metadataRow(
                                    OrbitL10n.tr("Host"),
                                    value: hostsById[hostId]?.displayName ?? (hostId.isEmpty ? "—" : hostId),
                                    palette: palette
                                )
                                metadataRow(
                                    OrbitL10n.tr("Model"),
                                    value: agent.model ?? agent.providerLabel,
                                    palette: palette
                                )
                                metadataRow(
                                    OrbitL10n.tr("Workspace"),
                                    value: OrbitPathLogic.shortPath(agent.cwd),
                                    palette: palette,
                                    monospaced: true
                                )
                                if let branch = reviewBranch, !branch.isEmpty {
                                    metadataRow(OrbitL10n.tr("Branch"), value: branch, palette: palette, monospaced: true)
                                }
                            }
                            .padding(12)
                        }
                    } else {
                        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("New Draft Workspace"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(OrbitPathLogic.shortPath(scope.rawCwd))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        quickCard(title: "Review", icon: "arrow.left.arrow.right", kind: .review, scope: scope, palette: palette)
                        quickCard(title: "Files", icon: "folder", kind: .files, scope: scope, palette: palette)
                        quickCard(title: "Terminal", icon: "terminal", kind: .terminal, scope: scope, palette: palette)
                        quickCard(title: "Side Question", icon: "bubble.left.and.text.bubble.right", kind: .sideQuestion, scope: scope, palette: palette)
                        quickCard(title: "Board", icon: "rectangle.3.group", kind: .board, scope: scope, palette: palette)
                        quickCard(title: "Artifacts", icon: "sparkles.rectangle.stack", kind: .artifacts, scope: scope, palette: palette)
                    }

                    if !subagents.isEmpty {
                        Text(OrbitL10n.fmt("Subagents (%d)", subagents.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        VStack(spacing: 4) {
                            ForEach(subagents.prefix(8)) { item in
                                OrbitOverviewHoverButton(cornerRadius: 7, palette: palette) {
                                    if let childId = item.childAgentId {
                                        scope.openInspectorTab(
                                            .subagent,
                                            title: item.title,
                                            targetId: "\(item.hostId)::\(childId)",
                                            parentAgentId: agentId,
                                            store: store
                                        )
                                    } else {
                                        scope.openInspectorTab(
                                            .subagent,
                                            title: item.title,
                                            targetId: item.id,
                                            providerSubagentId: item.providerSubagentId,
                                            parentAgentId: agentId,
                                            store: store
                                        )
                                    }
                                } label: {
                                    HStack(spacing: 7) {
                                        Circle()
                                            .fill(
                                                item.status == .awaitingPermission
                                                    ? palette.warning
                                                    : (item.status == .running ? palette.direct : palette.fgFaint)
                                            )
                                            .frame(width: 6, height: 6)
                                        Text(item.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.role.isEmpty ? subagentStatusText(item.status) : item.role)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                    }

                    if activeGoal != nil || !armedTimers.isEmpty {
                        Text(OrbitL10n.tr("Goal & Timers"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        OrbitMacSurfaceCard(cornerRadius: 8, fill: palette.elevated) {
                            VStack(alignment: .leading, spacing: 6) {
                                if let goal = activeGoal {
                                    HStack(spacing: 6) {
                                        Image(systemName: "target")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.fgSecondary)
                                        Text(goal.objective)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(2)
                                    }
                                }
                                ForEach(armedTimers.prefix(4), id: \.timerId) { timer in
                                    HStack(spacing: 6) {
                                        Image(systemName: "timer")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        Text(timer.conditionLabel.isEmpty ? timer.prompt : timer.conditionLabel)
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                        Spacer()
                                        Button(OrbitL10n.tr("Run")) {
                                            Task { @MainActor in
                                                await store.fireConditionalTimerNow(hostId: hostId, timerId: timer.timerId)
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                            }
                            .padding(10)
                        }
                    }

                    if !artifacts.isEmpty {
                        Text(OrbitL10n.fmt("Artifacts (%d)", artifacts.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        VStack(spacing: 4) {
                            ForEach(artifacts.prefix(6), id: \.artifactId) { item in
                                OrbitOverviewHoverButton(cornerRadius: 7, palette: palette) {
                                    scope.openInspectorTab(.artifacts, title: item.title, targetId: item.artifactId, store: store)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "sparkles.rectangle.stack")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        Text(item.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("v\(item.version)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                    }

                    if !diffs.isEmpty {
                        Text(OrbitL10n.fmt("Modified Files (%d)", diffs.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        VStack(spacing: 4) {
                            ForEach(diffs, id: \.path) { file in
                                OrbitOverviewHoverButton(cornerRadius: 7, palette: palette) {
                                    scope.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: file.path, store: store)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        Text(OrbitPathLogic.basename(file.path))
                                            .font(.system(size: 13, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("+\(file.additions)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.added)
                                        Text("-\(file.deletions)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.removed)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                    }
                }
                .padding(12)
            }
            .background(palette.canvas)
        }
    }

    // MARK: - Helpers & Non-Blocking Queued Dirty-Close Lifecycle

    private func toggleSplitPane(
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?
    ) {
        if secondaryTab != nil {
            store.sidePanel.setSplitSecondaryTab(id: nil)
            store.workbench.focusedInspectorSlot = 0
            return
        }
        if let candidate = openTabs.first(where: { $0.id != activeTab?.id }) {
            store.sidePanel.setSplitSecondaryTab(id: candidate.id)
            store.workbench.focusedInspectorSlot = 1
        }
    }

    static func dirtyFileCacheKeys(
        for tab: OrbitSidePanelTab,
        store: OrbitMacAppStore
    ) -> (rawKey: String, normKey: String?, scope: OrbitInspectorTabScopeContext)? {
        guard tab.kind == .fileViewer,
              let path = tab.targetId, !path.isEmpty else {
            return nil
        }
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        guard !scope.hostId.isEmpty else { return nil }
        let cwd = scope.effectiveCwd
        let rawKey = OrbitMacAppStore.filePreviewCacheKey(hostId: scope.hostId, cwd: cwd, path: path)
        let relPath = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(path, cwd: cwd)
        let normKey: String? = (!relPath.isEmpty && relPath != path)
            ? OrbitMacAppStore.filePreviewCacheKey(hostId: scope.hostId, cwd: cwd, path: relPath)
            : nil
        return (rawKey, normKey, scope)
    }

    private func isFileTabDirty(_ tab: OrbitSidePanelTab) -> Bool {
        guard let keys = Self.dirtyFileCacheKeys(for: tab, store: store) else { return false }
        if store.ui.hasDirtyFileDraft(forKey: keys.rawKey) {
            return true
        }
        if let normKey = keys.normKey, store.ui.hasDirtyFileDraft(forKey: normKey) {
            return true
        }
        return false
    }

    private func dirtyDraftLookup(
        for tab: OrbitSidePanelTab
    ) -> (key: String, content: String, scope: OrbitInspectorTabScopeContext)? {
        guard let keys = Self.dirtyFileCacheKeys(for: tab, store: store) else { return nil }
        if let content = store.ui.dirtyFileDraft(forKey: keys.rawKey) {
            return (keys.rawKey, content, keys.scope)
        }
        if let normKey = keys.normKey, let content = store.ui.dirtyFileDraft(forKey: normKey) {
            return (normKey, content, keys.scope)
        }
        return nil
    }

    private func quickCard(
        title: String,
        icon: String,
        kind: OrbitSidePanelTabKind,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        OrbitOverviewHoverButton(cornerRadius: 8, palette: palette) {
            if kind == .sideQuestion {
                scope.openInspectorTab(
                    .sideQuestion,
                    title: "/btw",
                    threadKey: OrbitMacSidePanelLaunchpadView.allocateFreshBtwThreadKey(),
                    store: store
                )
            } else {
                scope.openInspectorTab(kind, title: OrbitL10n.tr(title), store: store)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr(title))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func requestCloseWorkbenchTab(
        _ tab: OrbitSidePanelTab,
        unpinOnConfirm: Bool = false,
        unsplitOnConfirm: Bool = false
    ) {
        if isFileTabDirty(tab) {
            let item = PendingDirtyTabClose(
                tab: tab,
                unpinOnConfirm: unpinOnConfirm,
                unsplitOnConfirm: unsplitOnConfirm
            )
            if let existingIdx = pendingUnsavedCloseQueue.firstIndex(where: { $0.id == tab.id }) {
                pendingUnsavedCloseQueue[existingIdx] = item
            } else {
                pendingUnsavedCloseQueue.append(item)
            }
            focusTabForDirtyReview(tab)
            return
        }
        finalizeConfirmedTabClose(tab, unpin: unpinOnConfirm, unsplit: unsplitOnConfirm)
    }

    private func focusTabForDirtyReview(_ tab: OrbitSidePanelTab) {
        if store.sidePanel.splitSecondaryTab?.id == tab.id {
            store.workbench.focusedInspectorSlot = 1
        } else {
            let scopeKey = store.activeInspectorScope?.storageKey ?? "__draft__"
            store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
            store.sidePanel.selectTab(id: tab.id)
            store.workbench.focusedInspectorSlot = 0
        }
    }

    private func saveAndFinalizePendingClose(_ pending: PendingDirtyTabClose) {
        guard let dirty = dirtyDraftLookup(for: pending.tab),
              let path = pending.tab.targetId else {
            pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
            finalizeConfirmedTabClose(pending.tab, unpin: pending.unpinOnConfirm, unsplit: pending.unsplitOnConfirm)
            advanceToNextPendingDirtyTab()
            return
        }
        let etag = store.ui.filePreviewsByKey[dirty.key]?.etag
        isSavingPendingDirtyTab = true
        Task { @MainActor in
            defer { isSavingPendingDirtyTab = false }
            let result = await OrbitInspectorTabScopeContext.saveWorkspaceFileScoped(
                store: store,
                hostId: dirty.scope.hostId,
                cwd: dirty.scope.effectiveCwd,
                path: path,
                content: dirty.content,
                expectedEtag: etag
            )
            switch result {
            case .success:
                pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
                finalizeConfirmedTabClose(pending.tab, unpin: pending.unpinOnConfirm, unsplit: pending.unsplitOnConfirm)
                advanceToNextPendingDirtyTab()
            case let .failure(error):
                focusTabForDirtyReview(pending.tab)
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func discardAndFinalizePendingClose(_ pending: PendingDirtyTabClose) {
        if let keys = Self.dirtyFileCacheKeys(for: pending.tab, store: store) {
            store.ui.removeDirtyFileDraft(forKey: keys.rawKey)
            if let normKey = keys.normKey {
                store.ui.removeDirtyFileDraft(forKey: normKey)
            }
        }
        pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
        finalizeConfirmedTabClose(pending.tab, unpin: pending.unpinOnConfirm, unsplit: pending.unsplitOnConfirm)
        advanceToNextPendingDirtyTab()
    }

    private func advanceToNextPendingDirtyTab() {
        while let next = pendingUnsavedCloseQueue.first {
            let stillOpen = store.sidePanel.tabs.contains(where: { $0.id == next.tab.id })
            if !stillOpen {
                pendingUnsavedCloseQueue.removeFirst()
                continue
            }
            if !isFileTabDirty(next.tab) {
                pendingUnsavedCloseQueue.removeFirst()
                finalizeConfirmedTabClose(next.tab, unpin: next.unpinOnConfirm, unsplit: next.unsplitOnConfirm)
                continue
            }
            focusTabForDirtyReview(next.tab)
            break
        }
    }

    private func finalizeConfirmedTabClose(_ tab: OrbitSidePanelTab, unpin: Bool, unsplit: Bool) {
        if unsplit && store.sidePanel.splitSecondaryTab?.id == tab.id {
            store.sidePanel.setSplitSecondaryTab(id: nil)
            store.workbench.focusedInspectorSlot = 0
        }
        if unpin && tab.isPinned {
            store.sidePanel.setTabPinned(false, id: tab.id)
        }
        closeWorkbenchTab(tab)
    }

    private func closeBatchOfTabsSafely(_ removable: [OrbitSidePanelTab]) {
        let dirtyTabs = removable.filter { isFileTabDirty($0) }
        for cleanTab in removable where !isFileTabDirty(cleanTab) {
            closeWorkbenchTab(cleanTab)
        }
        guard !dirtyTabs.isEmpty else { return }
        for dirtyTab in dirtyTabs {
            let item = PendingDirtyTabClose(
                tab: dirtyTab,
                unpinOnConfirm: false,
                unsplitOnConfirm: store.sidePanel.splitSecondaryTab?.id == dirtyTab.id
            )
            if !pendingUnsavedCloseQueue.contains(where: { $0.id == dirtyTab.id }) {
                pendingUnsavedCloseQueue.append(item)
            }
        }
        if let first = pendingUnsavedCloseQueue.first {
            focusTabForDirtyReview(first.tab)
        }
    }

    private func closeOtherTabsSafely(keepingId tabId: String) {
        let removable = store.sidePanel.tabs.filter { $0.id != tabId && !$0.isPinned }
        closeBatchOfTabsSafely(removable)
    }

    private func closeTabsToRightSafely(ofId tabId: String) {
        let openTabs = store.sidePanel.tabs
        guard let pivot = openTabs.firstIndex(where: { $0.id == tabId }), pivot + 1 < openTabs.count else { return }
        let removable = openTabs[(pivot + 1)...].filter { !$0.isPinned }
        closeBatchOfTabsSafely(removable)
    }

    private func closeAllUnpinnedTabsSafely() {
        let removable = store.sidePanel.tabs.filter { !$0.isPinned }
        closeBatchOfTabsSafely(removable)
    }

    private func cleanupResourcesForClosingTab(_ tab: OrbitSidePanelTab) {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let hostId = scope.hostId
        if tab.kind == .terminal, !hostId.isEmpty {
            let activeScope = store.activeInspectorScope
            let otherScopesUseTerminalOnHost = store.sidePanel.model.scopes.contains { entry in
                guard entry.key != activeScope else { return false }
                return entry.value.tabs.contains {
                    $0.kind == .terminal && ($0.hostId ?? entry.key.hostId) == hostId
                }
            }
            guard !otherScopesUseTerminalOnHost else { return }

            let hasOtherTerminalTabInScope = store.sidePanel.tabs.contains {
                $0.id != tab.id && $0.kind == .terminal
            }
            var candidateIds = Set<String>()
            if let targetId = tab.targetId, !targetId.isEmpty {
                candidateIds.insert(targetId)
            }
            if !hasOtherTerminalTabInScope {
                if let hostTabs = store.ui.terminalTabsByHost[hostId] {
                    for slotTab in hostTabs where !slotTab.isDetached {
                        candidateIds.insert(slotTab.terminalId)
                    }
                }
                if let activeId = store.ui.activeTerminalIdByHost[hostId], !activeId.isEmpty {
                    candidateIds.insert(activeId)
                }
            }
            for termId in candidateIds {
                if !OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: termId) {
                    OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: termId)
                }
            }
        } else if tab.kind == .browser {
            OrbitMacBrowserSurfaceRegistry.shared.evictTab(
                tabId: tab.id,
                scopeKey: scope.inspectorScopeKey
            )
        }
    }

    private func closeWorkbenchTab(_ tab: OrbitSidePanelTab) {
        cleanupResourcesForClosingTab(tab)
        store.sidePanel.closeTab(id: tab.id)
    }

    private func subagentStatusText(_ status: OrbitOverviewSubagentItem.Status) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Running")
        case .awaitingPermission: return OrbitL10n.tr("Approval")
        case .completed: return OrbitL10n.tr("Done")
        case .failed: return OrbitL10n.tr("Failed")
        case .denied: return OrbitL10n.tr("Denied")
        case .idle: return OrbitL10n.tr("Idle")
        }
    }

    static func iconName(for tab: OrbitSidePanelTab) -> String {
        if tab.kind == .fileViewer, let path = tab.targetId, !path.isEmpty {
            return OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path))
        }
        switch tab.kind {
        case .overview: return "list.bullet"
        case .review: return "arrow.left.arrow.right"
        case .files: return "folder"
        case .fileViewer: return "doc.text"
        case .terminal: return "terminal"
        case .subagent, .peerSplit: return "person.2.wave.2"
        case .sideQuestion: return "bubble.left.and.text.bubble.right"
        case .board: return "rectangle.3.group"
        case .scripts: return "play.square.stack"
        case .artifacts: return "sparkles.rectangle.stack"
        case .browser: return "globe"
        }
    }

    @ViewBuilder
    private func metadataRow(_ label: String, value: String, palette: OrbitPalette, monospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 13, weight: .medium, design: monospaced ? .monospaced : .default))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
        }
    }
}

// MARK: - Accurate Left/Right Half Tab Reorder `DropDelegate` (`P1-INSP-02`)

private struct OrbitInspectorTabDropDelegate: DropDelegate {
    let targetTabId: String
    let tabWidth: CGFloat
    @Binding var draggedTabId: String?
    @Binding var dropTargetTabId: String?
    @Binding var dropInsertAfter: Bool
    let onReorder: (_ sourceId: String, _ targetId: String, _ insertAfter: Bool) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        if let draggedTabId, !draggedTabId.isEmpty {
            return draggedTabId != targetTabId
        }
        return info.hasItemsConforming(to: [.plainText, .utf8PlainText, .text])
    }

    func dropEntered(info: DropInfo) {
        updateIndicator(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updateIndicator(for: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if dropTargetTabId == targetTabId {
            dropTargetTabId = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let insertAfter = info.location.x >= (max(24, tabWidth) * 0.5)
        let knownSource = draggedTabId
        draggedTabId = nil
        dropTargetTabId = nil

        if let sourceId = knownSource, !sourceId.isEmpty, sourceId != targetTabId {
            onReorder(sourceId, targetTabId, insertAfter)
            return true
        }

        guard let provider = info.itemProviders(for: [.plainText, .utf8PlainText, .text]).first else {
            return false
        }
        let destId = targetTabId
        let callback = onReorder
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? NSString else { return }
            let sourceId = (raw as String).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sourceId.isEmpty, sourceId != destId else { return }
            Task { @MainActor in
                callback(sourceId, destId, insertAfter)
            }
        }
        return true
    }

    private func updateIndicator(for info: DropInfo) {
        if let draggedTabId, draggedTabId == targetTabId {
            if dropTargetTabId == targetTabId {
                dropTargetTabId = nil
            }
            return
        }
        let nextInsertAfter = info.location.x >= (max(24, tabWidth) * 0.5)
        if dropTargetTabId != targetTabId {
            dropTargetTabId = targetTabId
        }
        if dropInsertAfter != nextInsertAfter {
            dropInsertAfter = nextInsertAfter
        }
    }
}

// MARK: - Subscription-Isolated Tab Strip Leaf Views (`P2-PERF-05`)

private struct OrbitInspectorCatalogMenuView: View {
    @Bindable var store: OrbitMacAppStore
    let scopeKey: String
    let hasSecondaryTab: Bool
    let palette: OrbitPalette

    private var hasWorkspaceScripts: Bool {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: store.sidePanel.activeTab, store: store)
        if let wsId = scope.workspaceId, !wsId.isEmpty {
            if !store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId).isEmpty {
                return true
            }
        }
        return !store.activeWorkspaceScripts.isEmpty
    }

    private var catalogTabs: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] {
        var list: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] = [
            (.review, "Review", "arrow.left.arrow.right"),
            (.files, "Files", "folder"),
            (.terminal, "Terminal", "terminal"),
            (.sideQuestion, "Side Question", "bubble.left.and.text.bubble.right"),
            (.board, "Board", "rectangle.3.group"),
            (.artifacts, "Artifacts", "sparkles.rectangle.stack"),
            (.browser, "Browser", "globe"),
            (.overview, "Overview", "list.bullet"),
        ]
        if hasWorkspaceScripts {
            list.insert((.scripts, "Services", "play.square.stack"), at: 5)
        }
        return list
    }

    var body: some View {
        Menu {
            let scope = OrbitInspectorTabScopeContext.resolve(tab: store.sidePanel.activeTab, store: store)
            ForEach(catalogTabs, id: \.kind) { entry in
                Button {
                    store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                    if entry.kind == .sideQuestion {
                        scope.openInspectorTab(
                            .sideQuestion,
                            title: "/btw",
                            threadKey: OrbitMacSidePanelLaunchpadView.allocateFreshBtwThreadKey(),
                            store: store
                        )
                    } else {
                        scope.openInspectorTab(entry.kind, title: OrbitL10n.tr(entry.title), store: store)
                    }
                } label: {
                    Label(OrbitL10n.tr(entry.title), systemImage: entry.icon)
                }
            }
            Divider()
            Button {
                _ = store.reopenLastClosedSideTab()
            } label: {
                Label(OrbitL10n.tr("Reopen Closed Tab (⌘⇧T)"), systemImage: "arrow.uturn.backward")
            }
            if hasSecondaryTab {
                Button {
                    store.sidePanel.setSplitSecondaryTab(id: nil)
                } label: {
                    Label(OrbitL10n.tr("Close Split Pane"), systemImage: "rectangle")
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 14, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("Open Specific Workbench Tab"))
    }
}

private struct OrbitInspectorTabAvatarView: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab

    private struct ResolvedTabAvatarInfo {
        let seed: String
        let asset: OrbitSubagentAvatarAsset?
        let status: OrbitSubagentAvatarStatus
    }

    var body: some View {
        let info = resolveAvatarInfo()
        OrbitSubagentAvatarView(
            seed: info.seed,
            size: 16,
            assetOverride: info.asset,
            status: info.status
        )
    }

    private func resolveAvatarInfo() -> ResolvedTabAvatarInfo {
        let parsedTarget: (hostId: String?, agentId: String?) = {
            guard let raw = tab.targetId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return (nil, nil)
            }
            if let range = raw.range(of: "::") {
                return (String(raw[..<range.lowerBound]), String(raw[range.upperBound...]))
            }
            return (nil, raw)
        }()

        let resolvedHostId = parsedTarget.hostId
            ?? tab.hostId
            ?? store.activeInspectorScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? ""
        let targetAgentId = parsedTarget.agentId
        let providerSubId = tab.providerSubagentId?.trimmingCharacters(in: .whitespacesAndNewlines)

        if tab.kind == .subagent {
            let parentId = tab.parentAgentId ?? store.activeScope?.agentId ?? ""
            let parentHostId = tab.parentHostId ?? tab.hostId ?? store.activeScope?.hostId ?? resolvedHostId
            if !parentId.isEmpty, !parentHostId.isEmpty {
                let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
                let insights = store.stagePool.existingStore(
                    for: OrbitSessionScopeKey(hostId: parentHostId, agentId: parentId)
                )?.insights?.subagents ?? []
                let collected = OrbitMacStageOverviewLogic.collectSubagents(
                    hostId: parentHostId,
                    parentAgentId: parentId,
                    hostDetailsById: store.fleet.hostDetailsById,
                    hostsById: hostsById,
                    insightsSubagents: insights
                )
                let assigned = OrbitMacStageOverviewLogic.assignSubagentAvatars(collected)
                if let match = collected.first(where: { item in
                    if let targetAgentId, !targetAgentId.isEmpty,
                       item.childAgentId == targetAgentId || item.rawEntryId == targetAgentId {
                        return true
                    }
                    if let providerSubId, !providerSubId.isEmpty,
                       item.providerSubagentId == providerSubId || item.rawEntryId == providerSubId {
                        return true
                    }
                    return false
                }) {
                    return ResolvedTabAvatarInfo(
                        seed: match.avatarSeed,
                        asset: assigned[match.id],
                        status: match.avatarStatus
                    )
                }
            }
        }

        if let detail = store.fleet.hostDetailsById[resolvedHostId],
           let targetAgentId, !targetAgentId.isEmpty,
           let card = detail.agents.first(where: { $0.agentId == targetAgentId }) {
            let status: OrbitSubagentAvatarStatus = {
                if card.isAwaitingPermission { return .awaitingPermission }
                if card.isForegroundRunning || card.isRunning { return .running }
                let lower = card.statusLabel.lowercased()
                if lower.contains("err") || lower.contains("fail") { return .failed }
                if lower.contains("cancel") || lower.contains("stop") { return .canceled }
                return tab.kind == .peerSplit ? .idle : .completed
            }()
            var assignedAsset: OrbitSubagentAvatarAsset? = nil
            if tab.kind == .peerSplit, !card.workspaceId.isEmpty {
                let peers = detail.agents.filter { $0.workspaceId == card.workspaceId && $0.archivedAtRfc3339 == nil }
                let computed = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                assignedAsset = computed[card.agentId]
            }
            return ResolvedTabAvatarInfo(seed: card.agentId, asset: assignedAsset, status: status)
        }

        let fallbackSeed = targetAgentId ?? providerSubId ?? tab.title
        return ResolvedTabAvatarInfo(
            seed: fallbackSeed,
            asset: nil,
            status: tab.kind == .peerSplit ? .idle : .completed
        )
    }
}

private struct OrbitInspectorTabDirtyDotView: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab
    let isUnseen: Bool
    let palette: OrbitPalette

    private var isDirty: Bool {
        guard tab.kind == .fileViewer,
              let keys = OrbitMacInspectorView.dirtyFileCacheKeys(for: tab, store: store) else {
            return false
        }
        if store.ui.hasDirtyFileDraft(forKey: keys.rawKey) {
            return true
        }
        if let normKey = keys.normKey, store.ui.hasDirtyFileDraft(forKey: normKey) {
            return true
        }
        return false
    }

    var body: some View {
        if isDirty {
            Circle()
                .fill(palette.warning)
                .frame(width: 6, height: 6)
                .help(OrbitL10n.tr("Unsaved changes"))
        } else {
            OrbitInspectorTabLiveDot(
                store: store,
                tab: tab,
                isUnseen: isUnseen,
                palette: palette
            )
        }
    }
}

private struct OrbitMiddleClickCatcher: NSViewRepresentable {
    let onMiddleClick: () -> Void

    func makeNSView(context: Context) -> MiddleClickNSView {
        let view = MiddleClickNSView()
        view.onMiddleClick = onMiddleClick
        return view
    }

    func updateNSView(_ nsView: MiddleClickNSView, context: Context) {
        nsView.onMiddleClick = onMiddleClick
    }

    final class MiddleClickNSView: NSView {
        var onMiddleClick: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .otherMouseDown || event.type == .otherMouseUp else {
                return nil
            }
            return super.hitTest(point)
        }

        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber != 2 {
                super.otherMouseDown(with: event)
            }
        }

        override func otherMouseUp(with event: NSEvent) {
            if event.buttonNumber == 2 {
                onMiddleClick?()
            } else {
                super.otherMouseUp(with: event)
            }
        }
    }
}

private struct OrbitInspectorArtifactCountPill: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab
    let palette: OrbitPalette

    var body: some View {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let count = store.artifacts(hostId: scope.hostId, workspaceId: scope.workspaceId).count
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .padding(.vertical, 0.5)
                .background(palette.subtleFill, in: Capsule())
        }
    }
}

private struct OrbitInspectorTabLiveDot: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab
    let isUnseen: Bool
    let palette: OrbitPalette

    var body: some View {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let isStreaming: Bool = {
            switch tab.kind {
            case .sideQuestion:
                let tk = tab.threadKey ?? "default"
                let key = store.sideQuestionStorageKey(hostId: scope.hostId, agentId: scope.agentId, threadKey: tk)
                return store.ui.sideQuestionStreamingByThreadKey[key] == true
            case .scripts:
                if let wsId = scope.workspaceId, !wsId.isEmpty {
                    let scripts = store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId)
                    if !scripts.isEmpty {
                        return scripts.contains(where: { $0.status == .running })
                    }
                }
                return store.activeWorkspaceScripts.contains(where: { $0.status == .running })
            default:
                return false
            }
        }()

        if isStreaming {
            Circle()
                .fill(palette.direct)
                .frame(width: 6, height: 6)
        } else if isUnseen {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6, height: 6)
        }
    }
}

private struct OrbitOverviewHoverButton<Label: View>: View {
    let cornerRadius: CGFloat
    let palette: OrbitPalette
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            label()
                .background(
                    isHovered ? palette.subtleFill : palette.elevated,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(isHovered ? palette.borderStrong : palette.hairline, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct OrbitInspectorCompactTabPill<Content: View>: View {
    let isSelected: Bool
    let isSplit: Bool
    let isPinned: Bool
    let palette: OrbitPalette
    @ViewBuilder let content: (_ isHovered: Bool) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        content(isHovered)
            .padding(.leading, 8)
            .padding(.trailing, isPinned ? 8 : 5)
            .frame(height: 24)
            .background(
                isSelected ? palette.elevated : (isHovered ? palette.subtleFill : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? palette.hairline
                            : (isSplit ? palette.borderStrong : Color.clear),
                        lineWidth: 0.5
                    )
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}
