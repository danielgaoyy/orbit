import AppKit
import SwiftUI

// MARK: - Full Multi-Tab Right Side Panel Workbench (`docs/design/side-panel.md` Parity)

/// Observable visibility gate coordinated by `MainWorkspaceWindowController` so a collapsed
/// right Inspector split item renders `Color.clear` and tears down offscreen workbench subtrees
/// (diff viewers, subagent streams, WKWebView, terminal observers) with zero background subscriptions.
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

    private static let secondarySplitHeaderHeight: CGFloat = 29

    @State private var draggedTabId: String?
    @State private var dropTargetTabId: String?
    @State private var dropInsertAfter: Bool = true
    @State private var tabWidthsById: [String: CGFloat] = [:]

    private let catalogTabs: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] = [
        (.review, "Review", "arrow.left.arrow.right"),
        (.files, "Files", "folder"),
        (.terminal, "Terminal", "terminal"),
        (.sideQuestion, "Side Question", "bubble.left.and.text.bubble.right"),
        (.board, "Board", "rectangle.3.group"),
        (.scripts, "Scripts", "play.square.stack"),
        (.artifacts, "Artifacts", "sparkles.rectangle.stack"),
        (.browser, "Browser", "globe"),
        (.overview, "Overview", "list.bullet"),
    ]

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
        let browserTabs = openTabs.filter { $0.kind == .browser }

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

            // Primary / Split Workbench Area with Persistent Browser Surface Slot
            GeometryReader { geometry in
                let hasSplit = !isLaunchpadVisible
                    && secondaryTab != nil
                    && secondaryTab?.id != activeTab?.id
                let activeBrowserIdInPrimary: String? = (!isLaunchpadVisible && activeTab?.kind == .browser)
                    ? activeTab?.id
                    : nil
                let activeBrowserIdInSecondary: String? = (hasSplit && secondaryTab?.kind == .browser)
                    ? secondaryTab?.id
                    : nil

                ZStack {
                    if hasSplit, let secondaryTab {
                        let ratio = OrbitSidePanelScopeModel.clampSplitRatio(store.sidePanel.splitRatio)
                        let sashWidth: CGFloat = 7
                        let usableWidth = max(120, geometry.size.width - sashWidth)
                        let primaryWidth = usableWidth * CGFloat(ratio)
                        let secondaryWidth = max(60, usableWidth - primaryWidth)

                        HStack(spacing: 0) {
                            primaryPaneContainer(
                                activeTab: activeTab,
                                isLaunchpadVisible: false,
                                scopeKey: scopeKey,
                                palette: palette,
                                skipBrowserContent: activeBrowserIdInPrimary != nil
                            )
                            .frame(width: primaryWidth, height: geometry.size.height)

                            OrbitMacSplitSashView(
                                palette: palette,
                                totalWidth: usableWidth,
                                currentRatio: ratio,
                                onDragRatio: { next in
                                    store.sidePanel.setSplitRatio(next, persistImmediately: false)
                                },
                                onEndRatio: { next in
                                    store.sidePanel.setSplitRatio(next, persistImmediately: true)
                                },
                                onResetRatio: {
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                        store.sidePanel.setSplitRatio(0.5, persistImmediately: true)
                                    }
                                }
                            )
                            .frame(width: sashWidth, height: geometry.size.height)

                            VStack(spacing: 0) {
                                secondarySplitHeader(tab: secondaryTab, palette: palette)
                                OrbitMacHairline()
                                if activeBrowserIdInSecondary != nil {
                                    Color.clear
                                } else {
                                    tabContent(for: secondaryTab, palette: palette)
                                }
                            }
                            .frame(width: secondaryWidth, height: geometry.size.height)
                            .background(palette.drawer)
                        }
                    } else {
                        primaryPaneContainer(
                            activeTab: activeTab,
                            isLaunchpadVisible: isLaunchpadVisible,
                            scopeKey: scopeKey,
                            palette: palette,
                            skipBrowserContent: activeBrowserIdInPrimary != nil
                        )
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    }

                    // Persistent Browser Surface Slot (`SP-05`): keeps live `WKWebView`/CDP sessions
                    // mounted across tab switches inside the same session scope.
                    ForEach(browserTabs, id: \.id) { bTab in
                        let inPrimary = activeBrowserIdInPrimary == bTab.id
                        let inSecondary = activeBrowserIdInSecondary == bTab.id
                        let isBrowserVisible = inPrimary || inSecondary

                        let targetFrame: (width: CGFloat, height: CGFloat, offsetX: CGFloat, offsetY: CGFloat) = {
                            if hasSplit {
                                let ratio = OrbitSidePanelScopeModel.clampSplitRatio(store.sidePanel.splitRatio)
                                let sashWidth: CGFloat = 7
                                let usableWidth = max(120, geometry.size.width - sashWidth)
                                let primaryWidth = usableWidth * CGFloat(ratio)
                                let secondaryWidth = max(60, usableWidth - primaryWidth)
                                if inSecondary {
                                    let headerHeight = Self.secondarySplitHeaderHeight
                                    return (
                                        secondaryWidth,
                                        max(40, geometry.size.height - headerHeight),
                                        primaryWidth + sashWidth,
                                        headerHeight
                                    )
                                }
                                return (primaryWidth, geometry.size.height, 0, 0)
                            }
                            return (geometry.size.width, geometry.size.height, 0, 0)
                        }()

                        OrbitMacBrowserWorkbenchView(
                            store: store,
                            preferences: preferences,
                            initialUrl: bTab.targetId,
                            tabId: bTab.id,
                            isVisible: isBrowserVisible
                        )
                        .id("persistent-browser::\(scopeKey)::\(bTab.id)")
                        .frame(width: targetFrame.width, height: targetFrame.height)
                        .position(
                            x: targetFrame.offsetX + targetFrame.width / 2,
                            y: targetFrame.offsetY + targetFrame.height / 2
                        )
                        .opacity(isBrowserVisible ? 1 : 0)
                        .allowsHitTesting(isBrowserVisible)
                        .accessibilityHidden(!isBrowserVisible)
                    }
                }
            }
            .background(palette.drawer)
        }
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .onChange(of: store.workbench.inspectorCloseActiveTabNonce) { _, _ in
            if let active = store.sidePanel.activeTab,
               !(store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false) {
                confirmAndCloseWorkbenchTab(active)
            } else if openTabs.isEmpty {
                onClose()
            }
        }
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeWorkspaceId ?? "")") {
            await store.refreshWorkspaceScripts()
            await store.refreshInstalledPluginsForActiveHost()
        }
    }

    // MARK: - Header Tab Bar (Tahoe Native Translucent Chrome + Auto-Reveal + Overflow)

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
                            .frame(height: 25)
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
                .onChange(of: activeTab?.id) { _, newId in
                    guard let newId, !isLaunchpadVisible else { return }
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        proxy.scrollTo(newId, anchor: .center)
                    }
                }
            }

            Spacer(minLength: 4)

            // Tab Overflow Switcher when 4+ tabs are open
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
                                    systemImage: iconName(for: tab)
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
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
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

            // Isolated Header Utility Popovers (zero root `@Observable` invalidation!)
            OrbitInspectorServicesHeaderButton(store: store, preferences: preferences)
            OrbitInspectorPluginsHeaderButton(store: store)

            // Split Toggle Button (`SP-04`)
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

            // `+` Launchpad Button (`⌘T`) + Quick Catalog Menu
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

                Menu {
                    ForEach(catalogTabs, id: \.kind) { entry in
                        Button {
                            openTabAndHideLaunchpad(entry.kind, title: OrbitL10n.tr(entry.title), scopeKey: scopeKey)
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
                    if secondaryTab != nil {
                        Button {
                            store.sidePanel.setSplitSecondaryTab(id: nil)
                        } label: {
                            Label(OrbitL10n.tr("Close Split Pane"), systemImage: "rectangle")
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.fgFaint)
                        .frame(width: 14, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Open Specific Workbench Tab"))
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
        .background(.bar)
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
        let isDirty = isFileTabDirty(tab)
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
                        } else if !isSelected {
                            store.sidePanel.setSplitSecondaryTab(id: tab.id)
                        } else {
                            store.sidePanel.setSplitSecondaryTab(id: nil)
                        }
                    } else {
                        store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                        store.sidePanel.selectTab(id: tab.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if tab.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        if let avatarInfo = subagentTabAvatarInfo(for: tab) {
                            OrbitSubagentAvatarView(
                                seed: avatarInfo.seed,
                                size: 16,
                                assetOverride: avatarInfo.asset,
                                status: avatarInfo.status
                            )
                        } else {
                            Image(systemName: iconName(for: tab))
                                .font(.system(size: 11, weight: .medium))
                        }
                        Text(tab.title)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)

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

                        if tab.kind == .artifacts {
                            OrbitInspectorArtifactCountPill(store: store, palette: palette)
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
                        confirmAndCloseWorkbenchTab(tab)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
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
                    confirmAndCloseWorkbenchTab(tab)
                }
            }
        )
        .draggable(tab.id) {
            HStack(spacing: 5) {
                Image(systemName: iconName(for: tab))
                    .font(.system(size: 11))
                Text(tab.title)
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onAppear { draggedTabId = tab.id }
        }
        .dropDestination(for: String.self) { items, location in
            let width = max(24, tabWidthsById[tab.id] ?? 80)
            let insertAfter = location.x >= (width * 0.5)
            defer {
                draggedTabId = nil
                dropTargetTabId = nil
            }
            guard let sourceId = items.first, sourceId != tab.id else { return false }
            store.sidePanel.reorderTabs(sourceId: sourceId, targetId: tab.id, insertAfter: insertAfter)
            return true
        } isTargeted: { targeted in
            if targeted {
                dropTargetTabId = tab.id
                // Default visual indicator to leading edge when hovering leftmost tab, trailing otherwise
                if let firstId = store.sidePanel.tabs.first?.id, tab.id == firstId {
                    dropInsertAfter = false
                } else {
                    dropInsertAfter = true
                }
            } else if dropTargetTabId == tab.id {
                dropTargetTabId = nil
            }
        }
        .contextMenu {
            Button(tab.isPinned ? OrbitL10n.tr("Unpin Tab") : OrbitL10n.tr("Pin Tab")) {
                store.sidePanel.togglePinTab(id: tab.id)
            }
            if openTabCount > 1 && !isSelected {
                Button(isSplit ? OrbitL10n.tr("Unsplit Tab") : OrbitL10n.tr("Open in Split Pane (⌥-Click)")) {
                    store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                    store.sidePanel.setSplitSecondaryTab(id: isSplit ? nil : tab.id)
                }
            }
            Divider()
            Button(OrbitL10n.tr("Close Tab")) {
                if tab.isPinned {
                    store.sidePanel.setTabPinned(false, id: tab.id)
                }
                confirmAndCloseWorkbenchTab(tab)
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
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied relative path"), style: .info)
                }
                Button(OrbitL10n.tr("Reveal in Finder")) {
                    let base = (store.activeCwd as NSString).expandingTildeInPath
                    let full = path.hasPrefix("/") ? path : (base as NSString).appendingPathComponent(path)
                    _ = OrbitExternalEditorService.revealInFinder(full)
                }
            }
        }
    }

    @ViewBuilder
    private func primaryPaneContainer(
        activeTab: OrbitSidePanelTab?,
        isLaunchpadVisible: Bool,
        scopeKey: String,
        palette: OrbitPalette,
        skipBrowserContent: Bool
    ) -> some View {
        if isLaunchpadVisible {
            OrbitMacSidePanelLaunchpadView(
                store: store,
                preferences: preferences,
                onDismissLaunchpad: {
                    store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                }
            )
        } else if skipBrowserContent {
            Color.clear
        } else {
            tabContent(for: activeTab, palette: palette)
        }
    }

    @ViewBuilder
    private func secondarySplitHeader(tab: OrbitSidePanelTab, palette: OrbitPalette) -> some View {
        HStack(spacing: 6) {
            Image(systemName: iconName(for: tab))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.accentSky)
            Text(tab.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            Spacer()
            Button {
                let previousPrimary = store.sidePanel.activeTab?.id
                store.sidePanel.selectTab(id: tab.id)
                if let previousPrimary, previousPrimary != tab.id {
                    store.sidePanel.setSplitSecondaryTab(id: previousPrimary)
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Swap Primary & Secondary Panes"))

            Button {
                store.sidePanel.setSplitSecondaryTab(id: nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Close Split Pane"))
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(palette.elevated.opacity(0.65))
    }

    @ViewBuilder
    private func tabContent(for tab: OrbitSidePanelTab?, palette: OrbitPalette) -> some View {
        switch tab?.kind ?? .overview {
        case .overview:
            overviewPane(palette: palette)
        case .review:
            OrbitMacReviewWorkbenchView(store: store, preferences: preferences, initialSelectedPath: tab?.targetId)
        case .files:
            OrbitMacFilesExplorerView(store: store, preferences: preferences)
        case .fileViewer:
            if let path = tab?.targetId, !path.isEmpty {
                OrbitMacCodeEditorView(
                    store: store,
                    preferences: preferences,
                    path: path,
                    focusLine: tab?.focusLine,
                    focusEndLine: tab?.focusEndLine,
                    focusColumn: tab?.focusColumn,
                    focusNonce: tab?.focusNonce ?? 0
                )
            } else {
                OrbitMacFilesExplorerView(store: store, preferences: preferences)
            }
        case .terminal:
            OrbitMacTerminalWorkbenchView(store: store, preferences: preferences, terminalId: tab?.targetId)
        case .subagent:
            OrbitMacSubagentWorkbenchView(
                store: store,
                preferences: preferences,
                targetAgentId: tab?.targetId,
                providerSubagentId: tab?.providerSubagentId,
                parentAgentId: tab?.parentAgentId
            )
        case .peerSplit:
            OrbitMacPeerSplitWorkbenchView(
                store: store,
                preferences: preferences,
                targetAgentId: tab?.targetId
            )
        case .sideQuestion:
            OrbitMacSideQuestionWorkbenchView(
                store: store,
                preferences: preferences,
                threadKey: tab?.threadKey
            )
        case .board:
            OrbitMacWorkspaceBoardWorkbenchView(store: store, preferences: preferences)
        case .scripts:
            OrbitMacScriptsWorkbenchView(store: store, preferences: preferences)
        case .artifacts:
            OrbitMacArtifactsWorkbenchView(
                store: store,
                preferences: preferences,
                initialArtifactId: tab?.targetId
            )
        case .browser:
            OrbitMacBrowserWorkbenchView(
                store: store,
                preferences: preferences,
                initialUrl: tab?.targetId,
                tabId: tab?.id ?? "browser",
                isVisible: true
            )
        }
    }

    // MARK: - Live Session Overview Pane

    @ViewBuilder
    private func overviewPane(palette: OrbitPalette) -> some View {
        let hostId = store.activeScope?.hostId ?? store.fleet.selectedHostId ?? ""
        let agentId = store.activeScope?.agentId ?? ""
        let hostDetail = store.fleet.hostDetailsById[hostId]
        let insights = store.activeStageStore?.insights
        let diffs = store.activeStageStore?.sessionTurnDiffs ?? []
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
        let artifacts = OrbitMacStageOverviewLogic.collectArtifacts(
            hostArtifacts: hostDetail?.artifacts ?? store.activeArtifacts,
            workspaceId: store.activeAgent?.workspaceId,
            agentId: agentId
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let agent = store.activeAgent {
                    OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 7) {
                                OrbitProviderIcon(provider: agent.provider, size: 16)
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
                                value: store.fleet.activeHost?.displayName ?? store.fleet.selectedHostId ?? "—",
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
                            if let branch = store.activeBranch {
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
                            Text(OrbitPathLogic.shortPath(store.activeCwd))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    quickCard(title: "Review", icon: "arrow.left.arrow.right", kind: .review, palette: palette)
                    quickCard(title: "Files", icon: "folder", kind: .files, palette: palette)
                    quickCard(title: "Terminal", icon: "terminal", kind: .terminal, palette: palette)
                    quickCard(title: "Side Question", icon: "bubble.left.and.text.bubble.right", kind: .sideQuestion, palette: palette)
                    quickCard(title: "Board", icon: "rectangle.3.group", kind: .board, palette: palette)
                    quickCard(title: "Artifacts", icon: "sparkles.rectangle.stack", kind: .artifacts, palette: palette)
                }

                if !subagents.isEmpty {
                    Text(OrbitL10n.fmt("Subagents (%d)", subagents.count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    VStack(spacing: 4) {
                        ForEach(subagents.prefix(8)) { item in
                            Button {
                                if let childId = item.childAgentId {
                                    store.openInspectorTab(
                                        .subagent,
                                        title: item.title,
                                        targetId: "\(item.hostId)::\(childId)",
                                        parentAgentId: agentId
                                    )
                                } else {
                                    store.openInspectorTab(
                                        .subagent,
                                        title: item.title,
                                        targetId: item.id,
                                        providerSubagentId: item.providerSubagentId,
                                        parentAgentId: agentId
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
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(item.role.isEmpty ? subagentStatusText(item.status) : item.role)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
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
                                        .foregroundStyle(palette.accentSky)
                                    Text(goal.objective)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(2)
                                }
                            }
                            ForEach(armedTimers.prefix(4), id: \.timerId) { timer in
                                HStack(spacing: 6) {
                                    Image(systemName: "timer")
                                        .font(.system(size: 10.5))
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
                            Button {
                                store.openInspectorTab(.artifacts, title: item.title, targetId: item.artifactId)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "sparkles.rectangle.stack")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    Text(item.title)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("v\(item.version)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !diffs.isEmpty {
                    Text(OrbitL10n.fmt("Modified Files (%d)", diffs.count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    VStack(spacing: 4) {
                        ForEach(diffs, id: \.path) { file in
                            Button {
                                store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: file.path)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    Text(OrbitPathLogic.basename(file.path))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("+\(file.additions)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.added)
                                    Text("-\(file.deletions)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.removed)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    // MARK: - Helpers

    private func openTabAndHideLaunchpad(_ kind: OrbitSidePanelTabKind, title: String, scopeKey: String) {
        store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
        store.openInspectorTab(kind, title: title)
    }

    private func toggleSplitPane(
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?
    ) {
        if secondaryTab != nil {
            store.sidePanel.setSplitSecondaryTab(id: nil)
            return
        }
        if let candidate = openTabs.first(where: { $0.id != activeTab?.id }) {
            store.sidePanel.setSplitSecondaryTab(id: candidate.id)
        }
    }

    private func dirtyDraftKey(for tab: OrbitSidePanelTab) -> String? {
        guard tab.kind == .fileViewer,
              let path = tab.targetId, !path.isEmpty,
              let hostId = tab.hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
            return nil
        }
        let cwd = tab.cwd ?? store.activeCwd
        return "\(hostId)::\(cwd)::\(path)"
    }

    private func isFileTabDirty(_ tab: OrbitSidePanelTab) -> Bool {
        guard let key = dirtyDraftKey(for: tab) else { return false }
        return store.ui.dirtyFileDraftsByKey[key] != nil
    }

    private func quickCard(title: String, icon: String, kind: OrbitSidePanelTabKind, palette: OrbitPalette) -> some View {
        Button {
            store.openInspectorTab(kind, title: OrbitL10n.tr(title))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr(title))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    /// Guards dirty `.fileViewer` tabs with a non-blocking macOS window-attached sheet
    /// (`Save & Close` / `Discard Changes` / `Cancel`) before tearing down the tab.
    private func confirmAndCloseWorkbenchTab(_ tab: OrbitSidePanelTab) {
        guard isFileTabDirty(tab),
              let path = tab.targetId,
              let draftKey = dirtyDraftKey(for: tab),
              let draftContent = store.ui.dirtyFileDraftsByKey[draftKey] else {
            closeWorkbenchTab(tab)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = OrbitL10n.fmt("Save changes to \"%@\"?", OrbitPathLogic.basename(path))
        alert.informativeText = OrbitL10n.tr("Your unsaved edits will be lost if you close this tab without saving.")
        alert.addButton(withTitle: OrbitL10n.tr("Save & Close"))
        alert.addButton(withTitle: OrbitL10n.tr("Discard Changes"))
        alert.addButton(withTitle: OrbitL10n.tr("Cancel"))

        let handleChoice: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn:
                let etag = store.ui.filePreviewsByKey[draftKey]?.etag
                Task { @MainActor in
                    let result = await store.saveWorkspaceFileWithEtag(
                        path: path,
                        content: draftContent,
                        expectedEtag: etag
                    )
                    switch result {
                    case .success:
                        closeWorkbenchTab(tab)
                    case let .failure(error):
                        store.sidePanel.selectTab(id: tab.id)
                        store.showToast(error.localizedDescription, style: .error)
                    }
                }
            case .alertSecondButtonReturn:
                store.ui.removeDirtyFileDraft(forKey: draftKey)
                closeWorkbenchTab(tab)
            default:
                break
            }
        }

        if let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: hostWindow) { response in
                Task { @MainActor in
                    handleChoice(response)
                }
            }
        } else {
            handleChoice(.alertThirdButtonReturn)
        }
    }

    private func closeOtherTabsSafely(keepingId tabId: String) {
        let openTabs = store.sidePanel.tabs
        let removable = openTabs.filter { $0.id != tabId && !$0.isPinned }
        let dirtyTabs = removable.filter { isFileTabDirty($0) }
        if dirtyTabs.isEmpty {
            for tab in removable {
                cleanupResourcesForClosingTab(tab)
            }
            store.sidePanel.closeOtherTabs(keepingId: tabId)
        } else {
            for tab in removable where !isFileTabDirty(tab) {
                closeWorkbenchTab(tab)
            }
            if let firstDirty = dirtyTabs.first {
                store.sidePanel.selectTab(id: firstDirty.id)
                confirmAndCloseWorkbenchTab(firstDirty)
            }
        }
    }

    private func closeTabsToRightSafely(ofId tabId: String) {
        let openTabs = store.sidePanel.tabs
        guard let pivot = openTabs.firstIndex(where: { $0.id == tabId }), pivot + 1 < openTabs.count else { return }
        let removable = openTabs[(pivot + 1)...].filter { !$0.isPinned }
        let dirtyTabs = removable.filter { isFileTabDirty($0) }
        if dirtyTabs.isEmpty {
            for tab in removable {
                cleanupResourcesForClosingTab(tab)
            }
            store.sidePanel.closeTabsToRight(ofId: tabId)
        } else {
            for tab in removable where !isFileTabDirty(tab) {
                closeWorkbenchTab(tab)
            }
            if let firstDirty = dirtyTabs.first {
                store.sidePanel.selectTab(id: firstDirty.id)
                confirmAndCloseWorkbenchTab(firstDirty)
            }
        }
    }

    private func closeAllUnpinnedTabsSafely() {
        let removable = store.sidePanel.tabs.filter { !$0.isPinned }
        let dirtyTabs = removable.filter { isFileTabDirty($0) }
        if dirtyTabs.isEmpty {
            for tab in removable {
                cleanupResourcesForClosingTab(tab)
            }
            store.sidePanel.closeAllUnpinnedTabs()
        } else {
            for tab in removable where !isFileTabDirty(tab) {
                closeWorkbenchTab(tab)
            }
            if let firstDirty = dirtyTabs.first {
                store.sidePanel.selectTab(id: firstDirty.id)
                confirmAndCloseWorkbenchTab(firstDirty)
            }
        }
    }

    private func cleanupResourcesForClosingTab(_ tab: OrbitSidePanelTab) {
        if tab.kind == .terminal,
           let hostId = tab.hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId {
            // Never kill terminal surfaces referenced by any other session scope on the same host!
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
                if let activeId = store.activeTerminalId, !activeId.isEmpty {
                    candidateIds.insert(activeId)
                }
            }
            for termId in candidateIds {
                if !OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: termId) {
                    OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: termId)
                }
            }
        } else if tab.kind == .browser {
            let scopeOrHost = store.activeInspectorScope?.storageKey
                ?? store.fleet.selectedHostId
                ?? store.fleet.hosts.first?.hostId
                ?? ""
            OrbitMacBrowserSurfaceRegistry.shared.evict(surfaceKey: "\(scopeOrHost)::browser::\(tab.id)")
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

    private func subagentTabAvatarInfo(
        for tab: OrbitSidePanelTab
    ) -> (seed: String, asset: OrbitSubagentAvatarAsset?, status: OrbitSubagentAvatarStatus)? {
        guard tab.kind == .subagent || tab.kind == .peerSplit else { return nil }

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
            ?? store.activeScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? ""
        let targetAgentId = parsedTarget.agentId
        let providerSubId = tab.providerSubagentId?.trimmingCharacters(in: .whitespacesAndNewlines)

        if tab.kind == .subagent {
            let parentId = tab.parentAgentId ?? store.activeScope?.agentId ?? ""
            let parentHostId = tab.parentHostId ?? store.activeScope?.hostId ?? resolvedHostId
            if !parentId.isEmpty, !parentHostId.isEmpty {
                let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
                let insights = store.stagePool.existingStore(
                    for: OrbitSessionScopeKey(hostId: parentHostId, agentId: parentId)
                )?.insights?.subagents ?? []
                let subagents = OrbitMacStageOverviewLogic.collectSubagents(
                    hostId: parentHostId,
                    parentAgentId: parentId,
                    hostDetailsById: store.fleet.hostDetailsById,
                    hostsById: hostsById,
                    insightsSubagents: insights
                )
                let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(subagents)
                if let match = subagents.first(where: { item in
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
                    return (match.avatarSeed, avatarsById[match.id], match.avatarStatus)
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
                let wsId = card.workspaceId
                let peers = detail.agents.filter { $0.workspaceId == wsId && $0.archivedAtRfc3339 == nil }
                assignedAsset = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))[card.agentId]
            }
            return (card.agentId, assignedAsset, status)
        }

        let fallbackSeed = targetAgentId ?? providerSubId ?? tab.title
        return (fallbackSeed, nil, tab.kind == .peerSplit ? .idle : .completed)
    }

    private func iconName(for tab: OrbitSidePanelTab) -> String {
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
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11.5, weight: .medium, design: monospaced ? .monospaced : .default))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
        }
    }
}

// MARK: - Side Panel Launchpad (`⌘T` / New Tab Liquid Glass Tile Grid + Universal Omnibox)

struct OrbitMacSidePanelLaunchpadView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismissLaunchpad: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var omniboxQuery: String = ""
    @State private var matchedFiles: [String] = []
    @State private var selectedResultIndex: Int = 0
    @State private var prefetchedPaths: Set<String> = []
    @FocusState private var omniboxFocused: Bool

    private struct LaunchpadTile: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let badge: String?
        let badgePositive: Bool
        let action: () -> Void
    }

    var body: some View {
        let trimmed = omniboxQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let detectedUrl = Self.detectBrowserURL(from: trimmed)
        let btwQuestion = Self.extractBtwQuestion(from: trimmed)
        let tiles = buildTiles()
        let filteredTiles = trimmed.isEmpty
            ? tiles
            : tiles.filter {
                $0.title.localizedCaseInsensitiveContains(trimmed)
                    || $0.subtitle.localizedCaseInsensitiveContains(trimmed)
            }

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Universal Omnibox (`/btw`, URL, Fuzzy Actions & Files)
                HStack(spacing: 8) {
                    Image(systemName: btwQuestion != nil ? "bubble.left.and.text.bubble.right" : (detectedUrl != nil ? "globe" : "magnifyingglass"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(btwQuestion != nil || detectedUrl != nil ? palette.accentSky : palette.fgMuted)
                    TextField(
                        OrbitL10n.tr("Search files, open URL, or type /btw question…"),
                        text: $omniboxQuery
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($omniboxFocused)
                    .onKeyPress(.downArrow) {
                        let total = omniboxSelectableCount(
                            trimmed: trimmed,
                            detectedUrl: detectedUrl,
                            btwQuestion: btwQuestion,
                            filteredTiles: filteredTiles
                        )
                        if total > 0 {
                            selectedResultIndex = (selectedResultIndex + 1) % total
                            return .handled
                        }
                        return .ignored
                    }
                    .onKeyPress(.upArrow) {
                        let total = omniboxSelectableCount(
                            trimmed: trimmed,
                            detectedUrl: detectedUrl,
                            btwQuestion: btwQuestion,
                            filteredTiles: filteredTiles
                        )
                        if total > 0 {
                            selectedResultIndex = (selectedResultIndex - 1 + total) % total
                            return .handled
                        }
                        return .ignored
                    }
                    .onKeyPress(.escape) {
                        if !omniboxQuery.isEmpty {
                            omniboxQuery = ""
                            return .handled
                        } else if !store.sidePanel.tabs.isEmpty {
                            onDismissLaunchpad()
                            return .handled
                        }
                        return .ignored
                    }
                    .onSubmit {
                        executeOmnibox(trimmed: trimmed, detectedUrl: detectedUrl, btwQuestion: btwQuestion, filteredTiles: filteredTiles)
                    }
                    if !omniboxQuery.isEmpty {
                        Button {
                            omniboxQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)

                // Direct Omnibox Dispatch Banner (`/btw` or URL)
                if let btwQuestion, !btwQuestion.isEmpty {
                    Button {
                        dispatchBtw(btwQuestion)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .foregroundStyle(palette.accentSky)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr("Ask /btw Side Question"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(btwQuestion)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("↵")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .padding(10)
                        .orbitLiquidGlassSurface(cornerRadius: 10, interactive: true)
                    }
                    .buttonStyle(.plain)
                } else if let detectedUrl {
                    Button {
                        openBrowser(url: detectedUrl)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "globe")
                                .foregroundStyle(palette.direct)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr("Open in Sandboxed Browser"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(detectedUrl)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("↵")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .padding(10)
                        .orbitLiquidGlassSurface(cornerRadius: 10, interactive: true)
                    }
                    .buttonStyle(.plain)
                }

                // Liquid Glass Workbench Launcher Tile Grid
                if !filteredTiles.isEmpty {
                    Text(OrbitL10n.tr("Workbench Surfaces"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .textCase(.uppercase)

                    OrbitLiquidGlassGroup(spacing: 8) {
                        LazyVGrid(
                            columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(filteredTiles) { tile in
                                Button(action: tile.action) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 6) {
                                            Image(systemName: tile.icon)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(palette.fgPrimary)
                                            Spacer()
                                            if let badge = tile.badge, !badge.isEmpty {
                                                Text(badge)
                                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(tile.badgePositive ? palette.direct : palette.fgMuted)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        (tile.badgePositive ? palette.direct : palette.fgMuted).opacity(0.12),
                                                        in: Capsule()
                                                    )
                                            }
                                        }
                                        Text(tile.title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(tile.subtitle)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .orbitLiquidGlassSurface(cornerRadius: 11, interactive: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // Matching Workspace Files when Searching
                if !trimmed.isEmpty && !matchedFiles.isEmpty {
                    Text(OrbitL10n.tr("Workspace Files"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .textCase(.uppercase)

                    VStack(spacing: 3) {
                        let fileOffset = (btwQuestion != nil || detectedUrl != nil) ? 1 : 0
                        ForEach(Array(matchedFiles.prefix(12).enumerated()), id: \.element) { idx, path in
                            let isHighlighted = !trimmed.isEmpty && selectedResultIndex == (fileOffset + idx)
                            Button {
                                onDismissLaunchpad()
                                store.openFileAtLocation(path: path)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    Text(OrbitPathLogic.basename(path))
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Text(OrbitPathLogic.shortPath(path))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    isHighlighted ? palette.activeRowFill : palette.elevated,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(isHighlighted ? palette.borderStrong : Color.clear, lineWidth: 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                if hovering {
                                    prefetchFileIfNeeded(path: path)
                                }
                            }
                        }
                    }
                }

                // Inline Workspace Services Section
                if trimmed.isEmpty && !store.activeWorkspaceScripts.isEmpty {
                    Text(OrbitL10n.tr("Workspace Services"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .textCase(.uppercase)

                    VStack(spacing: 4) {
                        ForEach(store.activeWorkspaceScripts, id: \.name) { script in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(script.status == .running ? palette.direct : (script.status == .failed ? palette.danger : palette.fgFaint))
                                    .frame(width: 7, height: 7)
                                Text(script.name)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                if let port = script.port {
                                    Text(":\(port)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                Spacer()
                                if script.status == .running, let url = script.proxyUrl ?? script.port.map({ "http://127.0.0.1:\($0)" }) {
                                    Button(OrbitL10n.tr("Preview")) {
                                        openBrowser(url: url)
                                    }
                                    .controlSize(.mini)
                                }
                                Button(script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start")) {
                                    if script.status == .running {
                                        store.stopWorkspaceScript(name: script.name)
                                    } else {
                                        store.startWorkspaceScript(name: script.name)
                                    }
                                }
                                .controlSize(.mini)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }

                // Recent / Touched Files Section
                let recentFiles = recentTouchedFiles
                if trimmed.isEmpty && !recentFiles.isEmpty {
                    Text(OrbitL10n.tr("Recent & Modified Files"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .textCase(.uppercase)

                    VStack(spacing: 4) {
                        ForEach(recentFiles.prefix(8), id: \.path) { item in
                            Button {
                                onDismissLaunchpad()
                                store.openFileAtLocation(path: item.path)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(item.path)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    Text(OrbitPathLogic.basename(item.path))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    if item.additions > 0 || item.deletions > 0 {
                                        Text("+\(item.additions)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.added)
                                        Text("-\(item.deletions)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.removed)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                if hovering {
                                    prefetchFileIfNeeded(path: item.path)
                                }
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
        .background(palette.drawer)
        .onAppear {
            store.ensureWorkspaceFilesLoaded()
            omniboxFocused = true
        }
        .onChange(of: omniboxQuery) { _, newValue in
            selectedResultIndex = 0
            let q = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if q.isEmpty {
                matchedFiles = []
            } else {
                matchedFiles = OrbitMacFilesExplorerLogic.filterFiles(store.activeWorkspaceFiles, query: q, limit: 24)
            }
        }
    }

    private var recentTouchedFiles: [(path: String, additions: UInt32, deletions: UInt32)] {
        if let turnDiffs = store.activeStageStore?.sessionTurnDiffs, !turnDiffs.isEmpty {
            return turnDiffs.map { ($0.path, $0.additions, $0.deletions) }
        }
        if let gitDiffs = store.activeGitReview?.diffFiles, !gitDiffs.isEmpty {
            return gitDiffs.map { ($0.path, $0.additions, $0.deletions) }
        }
        return []
    }

    private func buildTiles() -> [LaunchpadTile] {
        let diffFiles = store.activeGitReview?.diffFiles ?? []
        let totalAdd = diffFiles.reduce(0) { $0 + Int($1.additions) }
        let totalDel = diffFiles.reduce(0) { $0 + Int($1.deletions) }
        let reviewBadge: String? = (totalAdd > 0 || totalDel > 0)
            ? "+\(totalAdd)/-\(totalDel)"
            : (store.activeGitReview?.changedFiles.isEmpty == false ? "\(store.activeGitReview?.changedFiles.count ?? 0)" : nil)

        let runningScripts = store.activeWorkspaceScripts.filter { $0.status == .running }
        let scriptsBadge: String? = store.activeWorkspaceScripts.isEmpty
            ? nil
            : "\(runningScripts.count)/\(store.activeWorkspaceScripts.count)"

        let detectedLocalUrl = runningScripts.first?.proxyUrl
            ?? runningScripts.first?.port.map { ":\($0)" }

        let terminalCount = store.fleet.activeHostDetail?.terminals.count ?? 0

        return [
            LaunchpadTile(
                id: "review",
                title: OrbitL10n.tr("Git Review"),
                subtitle: OrbitL10n.tr("Diffs, hunks, PR & Patrol"),
                icon: "arrow.left.arrow.right",
                badge: reviewBadge,
                badgePositive: false
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.review, title: OrbitL10n.tr("Review"))
            },
            LaunchpadTile(
                id: "files",
                title: OrbitL10n.tr("Files Explorer"),
                subtitle: OrbitL10n.tr("Browse & edit workspace"),
                icon: "folder",
                badge: store.activeWorkspaceFiles.isEmpty ? nil : "\(store.activeWorkspaceFiles.count)",
                badgePositive: false
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.files, title: OrbitL10n.tr("Files"))
            },
            LaunchpadTile(
                id: "terminal",
                title: OrbitL10n.tr("Terminal"),
                subtitle: OrbitL10n.tr("Multi-slot shim shells"),
                icon: "terminal",
                badge: terminalCount > 0 ? "\(terminalCount)" : nil,
                badgePositive: terminalCount > 0
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"))
            },
            LaunchpadTile(
                id: "sideQuestion",
                title: OrbitL10n.tr("Side Question"),
                subtitle: OrbitL10n.tr("Read-only /btw thread"),
                icon: "bubble.left.and.text.bubble.right",
                badge: store.isSideQuestionStreaming ? OrbitL10n.tr("Live") : nil,
                badgePositive: store.isSideQuestionStreaming
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.sideQuestion, title: OrbitL10n.tr("Side Question"))
            },
            LaunchpadTile(
                id: "board",
                title: OrbitL10n.tr("Mission Board"),
                subtitle: OrbitL10n.tr("Shared BOARD.md & peers"),
                icon: "rectangle.3.group",
                badge: store.activeWorkspaceBoard.map { "r\($0.revision)" },
                badgePositive: false
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.board, title: OrbitL10n.tr("Board"))
            },
            LaunchpadTile(
                id: "scripts",
                title: OrbitL10n.tr("Scripts"),
                subtitle: OrbitL10n.tr("Dev servers & tunnels"),
                icon: "play.square.stack",
                badge: scriptsBadge,
                badgePositive: !runningScripts.isEmpty
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.scripts, title: OrbitL10n.tr("Scripts"))
            },
            LaunchpadTile(
                id: "artifacts",
                title: OrbitL10n.tr("Artifacts"),
                subtitle: OrbitL10n.tr("MCP Apps, SVG & previews"),
                icon: "sparkles.rectangle.stack",
                badge: store.activeArtifacts.isEmpty ? nil : "\(store.activeArtifacts.count)",
                badgePositive: false
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.artifacts, title: OrbitL10n.tr("Artifacts"))
            },
            LaunchpadTile(
                id: "browser",
                title: OrbitL10n.tr("Browser"),
                subtitle: OrbitL10n.tr("Preview & live CDP"),
                icon: "globe",
                badge: detectedLocalUrl,
                badgePositive: detectedLocalUrl != nil
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: runningScripts.first?.proxyUrl)
            },
            LaunchpadTile(
                id: "overview",
                title: OrbitL10n.tr("Overview"),
                subtitle: OrbitL10n.tr("Session metadata & diffs"),
                icon: "list.bullet",
                badge: store.activeBranch,
                badgePositive: false
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.overview, title: OrbitL10n.tr("Overview"))
            },
            LaunchpadTile(
                id: "quickOpen",
                title: OrbitL10n.tr("Quick Open"),
                subtitle: OrbitL10n.tr("Jump to file or :line"),
                icon: "doc.text.magnifyingglass",
                badge: "⌘P",
                badgePositive: false
            ) {
                NSApp.sendAction(#selector(OrbitMacAppDelegate.openQuickOpenAction(_:)), to: nil, from: nil)
            },
        ]
    }

    private func omniboxSelectableCount(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        filteredTiles: [LaunchpadTile]
    ) -> Int {
        guard !trimmed.isEmpty else { return filteredTiles.count }
        var count = 0
        if btwQuestion != nil || detectedUrl != nil { count += 1 }
        count += min(matchedFiles.count, 12)
        count += filteredTiles.count
        return count
    }

    private func prefetchFileIfNeeded(path: String) {
        guard !path.isEmpty, prefetchedPaths.insert(path).inserted else { return }
        if prefetchedPaths.count > 48 {
            prefetchedPaths.removeAll(keepingCapacity: true)
            prefetchedPaths.insert(path)
        }
        Task { @MainActor in
            await store.loadFilePreview(path: path)
        }
    }

    private func executeOmnibox(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        filteredTiles: [LaunchpadTile]
    ) {
        if !trimmed.isEmpty {
            var cursor = selectedResultIndex
            if let btwQuestion, !btwQuestion.isEmpty {
                if cursor == 0 {
                    dispatchBtw(btwQuestion)
                    return
                }
                cursor -= 1
            } else if let detectedUrl {
                if cursor == 0 {
                    openBrowser(url: detectedUrl)
                    return
                }
                cursor -= 1
            }
            let visibleFiles = Array(matchedFiles.prefix(12))
            if cursor >= 0 && cursor < visibleFiles.count {
                onDismissLaunchpad()
                store.openFileAtLocation(path: visibleFiles[cursor])
                return
            }
            cursor -= visibleFiles.count
            if cursor >= 0 && cursor < filteredTiles.count {
                filteredTiles[cursor].action()
                return
            }
        }
        if let btwQuestion, !btwQuestion.isEmpty {
            dispatchBtw(btwQuestion)
        } else if let detectedUrl {
            openBrowser(url: detectedUrl)
        } else if let firstFile = matchedFiles.first {
            onDismissLaunchpad()
            store.openFileAtLocation(path: firstFile)
        } else if let firstTile = filteredTiles.first {
            firstTile.action()
        }
    }

    private func dispatchBtw(_ question: String) {
        onDismissLaunchpad()
        let freshThreadKey = "btw-\(UUID().uuidString.prefix(8).lowercased())"
        store.openInspectorTab(
            .sideQuestion,
            title: OrbitL10n.tr("Side Question"),
            threadKey: freshThreadKey
        )
        guard let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else { return }
        let agentId = store.activeScope?.agentId ?? ""
        Task { @MainActor in
            await store.askSideQuestionScoped(
                hostId: hostId,
                agentId: agentId,
                threadKey: freshThreadKey,
                question: question
            )
        }
    }

    private func openBrowser(url: String) {
        onDismissLaunchpad()
        store.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: url)
    }

    private static func extractBtwQuestion(from raw: String) -> String? {
        if raw.lowercased().hasPrefix("/btw ") {
            return String(raw.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if raw.hasPrefix("? ") {
            return String(raw.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    static func detectBrowserURL(from raw: String) -> String? {
        guard !raw.isEmpty, !raw.contains(where: \.isWhitespace) else { return nil }
        let lower = raw.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            return raw
        }
        if raw.hasPrefix(":"), let port = UInt16(raw.dropFirst()), port > 0 {
            return "http://127.0.0.1:\(port)"
        }
        if lower.hasPrefix("localhost:") || lower == "localhost" || raw.hasPrefix("127.0.0.1:") || raw == "127.0.0.1" {
            return "http://\(raw)"
        }
        // IPv4 address with optional port/path (e.g. 192.168.1.10:3000)
        let hostSegment = raw.split(separator: "/", maxSplits: 1).first.map(String.init) ?? raw
        let hostOnly = hostSegment.split(separator: ":", maxSplits: 1).first.map(String.init) ?? hostSegment
        let ipv4Parts = hostOnly.split(separator: ".")
        if ipv4Parts.count == 4, ipv4Parts.allSatisfy({ UInt8($0) != nil }) {
            return "http://\(raw)"
        }
        // Bare domain with a known TLD (avoid treating source files like App.swift / main.rs as URLs)
        let domainParts = hostOnly.lowercased().split(separator: ".")
        let knownTlds: Set<String> = [
            "com", "org", "net", "io", "dev", "app", "ai", "co", "gov", "edu",
            "local", "localhost", "xyz", "me", "gg", "tv", "so", "sh", "cloud",
        ]
        if domainParts.count >= 2,
           let tld = domainParts.last.map(String.init),
           knownTlds.contains(tld),
           !raw.hasPrefix("."),
           !raw.hasPrefix("/") {
            return "https://\(raw)"
        }
        return nil
    }
}

// MARK: - Draggable Vertical Split Sash (`SP-04`)

private struct OrbitMacSplitSashView: View {
    let palette: OrbitPalette
    let totalWidth: CGFloat
    let currentRatio: Double
    let onDragRatio: (Double) -> Void
    let onEndRatio: (Double) -> Void
    let onResetRatio: () -> Void

    @State private var isHovered: Bool = false
    @State private var dragStartRatio: Double?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(palette.hairline)
                .frame(width: 0.5)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(isHovered ? palette.accentSky : palette.fgFaint.opacity(0.45))
                .frame(width: isHovered ? 3 : 2, height: 28)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering && !isHovered {
                isHovered = true
                NSCursor.resizeLeftRight.push()
            } else if !hovering && isHovered {
                isHovered = false
                NSCursor.pop()
            }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.pop()
            }
        }
        .onTapGesture(count: 2) {
            onResetRatio()
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let base = dragStartRatio ?? currentRatio
                    if dragStartRatio == nil { dragStartRatio = base }
                    let delta = Double(value.translation.width / max(1, totalWidth))
                    onDragRatio(OrbitSidePanelScopeModel.clampSplitRatio(base + delta))
                }
                .onEnded { value in
                    let base = dragStartRatio ?? currentRatio
                    dragStartRatio = nil
                    let delta = Double(value.translation.width / max(1, totalWidth))
                    onEndRatio(OrbitSidePanelScopeModel.clampSplitRatio(base + delta))
                }
        )
    }
}

// MARK: - AppKit Middle-Click Catcher (Zero Interference with Left Click / Drag / ContextMenu)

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

// MARK: - Isolated Header Subviews (Eliminate Root `@Observable` Over-Invalidation)

private struct OrbitInspectorServicesHeaderButton: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.orbitPalette) private var palette
    @State private var showServicesPopover: Bool = false

    var body: some View {
        let scripts = store.activeWorkspaceScripts
        if !scripts.isEmpty || store.activeWorkspaceId != nil {
            let runningCount = scripts.filter { $0.status == .running }.count
            Button {
                showServicesPopover.toggle()
                if showServicesPopover {
                    Task { @MainActor in await store.refreshWorkspaceScripts() }
                }
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(runningCount > 0 ? palette.direct : palette.fgFaint.opacity(0.6))
                        .frame(width: 6, height: 6)
                    if runningCount > 0 {
                        Text("\(runningCount)/\(scripts.count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                    } else {
                        Image(systemName: "play.square.stack")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(
                    showServicesPopover ? palette.activeRowFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Workspace Services & Scripts"))
            .popover(isPresented: $showServicesPopover, arrowEdge: .bottom) {
                OrbitMacInspectorServicesPopover(store: store, preferences: preferences) {
                    showServicesPopover = false
                }
            }
        }
    }
}

private struct OrbitInspectorPluginsHeaderButton: View {
    @Bindable var store: OrbitMacAppStore
    @Environment(\.orbitPalette) private var palette
    @State private var showPluginsPopover: Bool = false

    var body: some View {
        let hasUiPlugins = store.installedPlugins.contains { plugin in
            plugin.enabled && plugin.manifest.uiSlots.contains(where: {
                $0.slot == .sidePanelTab || $0.slot == .stageCard
            })
        }
        if hasUiPlugins {
            Button {
                showPluginsPopover.toggle()
            } label: {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(showPluginsPopover ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 22, height: 22)
                    .background(
                        showPluginsPopover ? palette.activeRowFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Workspace Plugins"))
            .popover(isPresented: $showPluginsPopover, arrowEdge: .bottom) {
                OrbitMacWorkspacePluginsPopover(store: store)
            }
        }
    }
}

private struct OrbitInspectorArtifactCountPill: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette

    var body: some View {
        let count = store.activeArtifacts.count
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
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
        let isStreaming: Bool = {
            switch tab.kind {
            case .sideQuestion:
                let hostId = tab.hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
                let agentId = store.activeScope?.agentId ?? ""
                let tk = tab.threadKey ?? "default"
                let key = store.sideQuestionStorageKey(hostId: hostId, agentId: agentId, threadKey: tk)
                return store.ui.sideQuestionStreamingByThreadKey[key] == true
            case .scripts:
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

// MARK: - Header Popover: Workspace Services / Scripts (`SP-06`, `SCRIPT-02`)

private struct OrbitMacInspectorServicesPopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
        let isRemoteHost = !(store.fleet.activeHost?.isLocal ?? true)

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(OrbitL10n.tr("Workspace Services"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    Task { @MainActor in await store.refreshWorkspaceScripts() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }

            OrbitMacHairline()

            if store.activeWorkspaceScripts.isEmpty {
                Text(OrbitL10n.tr("No workspace scripts configured."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 6) {
                    ForEach(store.activeWorkspaceScripts, id: \.name) { script in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(statusColor(script.status, palette: palette))
                                    .frame(width: 7, height: 7)
                                Text(script.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                if let port = script.port {
                                    Text(":\(port)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(palette.subtleFill, in: Capsule())
                                }
                                Spacer()
                                if let tid = script.terminalId, !tid.isEmpty {
                                    Button(OrbitL10n.tr("Logs")) {
                                        onDismiss()
                                        store.openInspectorTab(.terminal, title: script.name, targetId: tid)
                                    }
                                    .controlSize(.mini)
                                }
                                Button(script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start")) {
                                    if script.status == .running {
                                        store.stopWorkspaceScript(name: script.name)
                                    } else {
                                        store.startWorkspaceScript(name: script.name)
                                    }
                                }
                                .controlSize(.mini)
                            }

                            if script.status == .running, let targetUrl = script.proxyUrl ?? script.port.map({ "http://127.0.0.1:\($0)" }) {
                                HStack(spacing: 6) {
                                    Button {
                                        openServiceUrl(script: script, fallbackUrl: targetUrl, hostId: hostId, isRemoteHost: isRemoteHost)
                                    } label: {
                                        Label(targetUrl, systemImage: isRemoteHost ? "lock.shield" : "globe")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.accentSky)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(targetUrl, forType: .string)
                                        store.showToast(OrbitL10n.tr("Copied service URL"), style: .info)
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.system(size: 10))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    .buttonStyle(.plain)
                                }
                            } else {
                                Text(script.command)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                            }

                            if let err = script.lastError, !err.isEmpty {
                                Text(err)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.danger)
                                    .lineLimit(2)
                            }
                        }
                        .padding(8)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 320)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }

    private func statusColor(_ status: FfiWorkspaceScriptStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .running: return palette.direct
        case .failed: return palette.danger
        case .stopped: return palette.fgFaint
        }
    }

    private func openServiceUrl(
        script: FfiWorkspaceScriptInfo,
        fallbackUrl: String,
        hostId: String?,
        isRemoteHost: Bool
    ) {
        onDismiss()
        if isRemoteHost, let hostId, let port = script.port {
            Task { @MainActor in
                let proxyHost = script.proxyUrl.flatMap { URL(string: $0)?.host }
                if let tunneled = await store.openRemotePreviewTunnel(hostId: hostId, port: port, proxyHost: proxyHost) {
                    store.openInspectorTab(.browser, title: script.name, targetId: tunneled)
                }
            }
        } else {
            store.openInspectorTab(.browser, title: script.name, targetId: fallbackUrl)
        }
    }
}

/// Isolated hover chrome for Inspector tabs so hovering a single tab reveals its close button
/// and subtle surface lift at 120Hz without re-evaluating sibling tabs or the Inspector body.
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

// MARK: - Preserved 120Hz Workspace Files Filter Logic (Unit Tested by `OrbitMacTests`)

public enum OrbitMacFilesExplorerLogic {
    /// Early-exit case-insensitive file filter capping matches at `limit` (stops scanning large
    /// 10,000-file repos the instant 250 unique matches are found instead of filtering the full array).
    public static func filterFiles(_ files: [String], query: String, limit: Int = 250) -> [String] {
        guard limit > 0, !files.isEmpty else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [String] = []
        out.reserveCapacity(min(limit, files.count))
        var seen: Set<String> = []
        seen.reserveCapacity(min(limit, files.count))

        if trimmed.isEmpty {
            for path in files {
                guard seen.insert(path).inserted else { continue }
                out.append(path)
                if out.count >= limit { break }
            }
            return out
        }

        for path in files {
            if path.range(of: trimmed, options: .caseInsensitive) != nil {
                guard seen.insert(path).inserted else { continue }
                out.append(path)
                if out.count >= limit { break }
            }
        }
        return out
    }
}
