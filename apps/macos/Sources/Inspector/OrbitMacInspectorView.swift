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

    @State private var draggedTabId: String?
    @State private var dropTargetTabId: String?
    @State private var showServicesPopover: Bool = false
    @State private var showPluginsPopover: Bool = false

    private let catalogTabs: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] = [
        (.review, "Review", "arrow.left.arrow.right"),
        (.files, "Files", "folder"),
        (.terminal, "Terminal", "terminal"),
        (.sideQuestion, "/btw", "bubble.left.and.text.bubble.right"),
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
        let scopeKey = store.activeScope?.storageKey ?? "__draft__"
        let openTabs = store.sidePanel.tabs
        let activeTab = store.sidePanel.activeTab
        let secondaryTab = store.sidePanel.splitSecondaryTab
        let isLaunchpadVisible = openTabs.isEmpty
            || (store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false)
        let browserTabs = openTabs.filter { $0.kind == .browser }
        let uiPlugins = enabledWorkspaceUiPlugins
        let runningScriptsCount = store.activeWorkspaceScripts.filter { $0.status == .running }.count

        VStack(spacing: 0) {
            tabBarHeader(
                palette: palette,
                scopeKey: scopeKey,
                openTabs: openTabs,
                activeTab: activeTab,
                secondaryTab: secondaryTab,
                isLaunchpadVisible: isLaunchpadVisible,
                runningScriptsCount: runningScriptsCount,
                uiPlugins: uiPlugins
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
                                    let headerHeight: CGFloat = 29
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
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeWorkspaceId ?? "")") {
            await store.refreshWorkspaceScripts()
            await store.refreshInstalledPluginsForActiveHost()
        }
    }

    // MARK: - Header Tab Bar

    @ViewBuilder
    private func tabBarHeader(
        palette: OrbitPalette,
        scopeKey: String,
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?,
        isLaunchpadVisible: Bool,
        runningScriptsCount: Int,
        uiPlugins: [FfiInstalledPlugin]
    ) -> some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    if openTabs.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "square.grid.2x2")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.accentSky)
                            Text(OrbitL10n.tr("Launchpad"))
                                .font(.system(size: 11.5, weight: .semibold))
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
                        }
                    }
                }
            }

            Spacer(minLength: 4)

            // Header Utility Popovers: Services / Scripts (`SP-06`)
            if !store.activeWorkspaceScripts.isEmpty || store.activeWorkspaceId != nil {
                Button {
                    showServicesPopover.toggle()
                    if showServicesPopover {
                        Task { @MainActor in await store.refreshWorkspaceScripts() }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(runningScriptsCount > 0 ? palette.direct : palette.fgFaint.opacity(0.6))
                            .frame(width: 6, height: 6)
                        if runningScriptsCount > 0 {
                            Text("\(runningScriptsCount)/\(store.activeWorkspaceScripts.count)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                        } else {
                            Image(systemName: "play.square.stack")
                                .font(.system(size: 10.5, weight: .medium))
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

            // Header Utility Popovers: Workspace Plugins (`PLUG-01`)
            if !uiPlugins.isEmpty {
                Button {
                    showPluginsPopover.toggle()
                } label: {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(showPluginsPopover ? palette.accentSky : palette.fgMuted)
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

            // Split Toggle Button (`SP-04`)
            if openTabs.count > 1 {
                Button {
                    toggleSplitPane(openTabs: openTabs, activeTab: activeTab, secondaryTab: secondaryTab)
                } label: {
                    Image(systemName: secondaryTab != nil ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(secondaryTab != nil ? palette.accentSky : palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(secondaryTab != nil ? OrbitL10n.tr("Close Split Pane") : OrbitL10n.tr("Split Active Tab (⌥-Click Tab)"))
            }

            // `+` Launchpad Button (`⌘T`) + Quick Catalog Menu
            HStack(spacing: 1) {
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        let next = !(store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false)
                        store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = openTabs.isEmpty ? true : next
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isLaunchpadVisible ? palette.accentSky : palette.fgMuted)
                        .frame(width: 22, height: 22)
                        .background(
                            isLaunchpadVisible ? palette.activeRowFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("New Tab Launchpad (⌘T)"))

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
                        if store.sidePanel.reopenLastClosedTab() != nil {
                            store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                        }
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

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Close Side Panel (⌘\\)"))
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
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
        let isDirty = isFileTabDirty(tab)
        let isStreaming = isTabLiveBusy(tab)
        let isDropTarget = dropTargetTabId == tab.id && draggedTabId != tab.id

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
                    Image(systemName: iconName(for: tab))
                        .font(.system(size: 10.5, weight: .medium))
                    Text(tab.title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)

                    if isDirty {
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 5.5, height: 5.5)
                            .help(OrbitL10n.tr("Unsaved changes"))
                    } else if isStreaming {
                        Circle()
                            .fill(palette.direct)
                            .frame(width: 5.5, height: 5.5)
                    } else if isUnseen {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5.5, height: 5.5)
                    }

                    if tab.kind == .artifacts && !store.activeArtifacts.isEmpty {
                        Text("\(store.activeArtifacts.count)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(palette.subtleFill, in: Capsule())
                    }

                    if isSplit {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 9))
                            .foregroundStyle(palette.accentSky)
                    }
                }
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
            }
            .buttonStyle(.plain)

            Button {
                closeWorkbenchTab(tab)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(palette.fgFaint)
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 25)
        .background(
            isSelected ? palette.activeRowFill : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isDropTarget ? palette.accentSky : (isSplit ? palette.accentSky.opacity(0.45) : Color.clear),
                    lineWidth: isDropTarget ? 1.5 : 0.75
                )
        )
        .overlay(
            OrbitMiddleClickCatcher {
                closeWorkbenchTab(tab)
            }
        )
        .draggable(tab.id) {
            HStack(spacing: 5) {
                Image(systemName: iconName(for: tab))
                    .font(.system(size: 10.5))
                Text(tab.title)
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onAppear { draggedTabId = tab.id }
        }
        .dropDestination(for: String.self) { items, _ in
            defer {
                draggedTabId = nil
                dropTargetTabId = nil
            }
            guard let sourceId = items.first, sourceId != tab.id else { return false }
            store.sidePanel.reorderTabs(sourceId: sourceId, targetId: tab.id, insertAfter: true)
            return true
        } isTargeted: { targeted in
            dropTargetTabId = targeted ? tab.id : (dropTargetTabId == tab.id ? nil : dropTargetTabId)
        }
        .contextMenu {
            if openTabCount > 1 && !isSelected {
                Button(isSplit ? OrbitL10n.tr("Unsplit Tab") : OrbitL10n.tr("Open in Split Pane (⌥-Click)")) {
                    store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                    store.sidePanel.setSplitSecondaryTab(id: isSplit ? nil : tab.id)
                }
            }
            Button(OrbitL10n.tr("Close Tab")) {
                closeWorkbenchTab(tab)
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

    // MARK: - Overview Pane

    @ViewBuilder
    private func overviewPane(palette: OrbitPalette) -> some View {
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
                    Text(OrbitL10n.tr("Select a session to inspect details"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgMuted)
                        .padding(16)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    quickCard(title: "Review", icon: "arrow.left.arrow.right", kind: .review, palette: palette)
                    quickCard(title: "Files", icon: "folder", kind: .files, palette: palette)
                    quickCard(title: "Terminal", icon: "terminal", kind: .terminal, palette: palette)
                    quickCard(title: "/btw", icon: "bubble.left.and.text.bubble.right", kind: .sideQuestion, palette: palette)
                    quickCard(title: "Board", icon: "rectangle.3.group", kind: .board, palette: palette)
                    quickCard(title: "Artifacts", icon: "sparkles.rectangle.stack", kind: .artifacts, palette: palette)
                }

                if let diffs = store.activeStageStore?.sessionTurnDiffs, !diffs.isEmpty {
                    Text(OrbitL10n.tr("Modified Files"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    VStack(spacing: 4) {
                        ForEach(diffs, id: \.path) { file in
                            Button {
                                store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: file.path)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                        .font(.system(size: 10.5))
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

    private var enabledWorkspaceUiPlugins: [FfiInstalledPlugin] {
        store.installedPlugins.filter { plugin in
            plugin.enabled && plugin.manifest.uiSlots.contains(where: {
                $0.slot == .sidePanelTab || $0.slot == .stageCard
            })
        }
    }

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

    private func isFileTabDirty(_ tab: OrbitSidePanelTab) -> Bool {
        guard tab.kind == .fileViewer,
              let path = tab.targetId, !path.isEmpty,
              let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
            return false
        }
        return store.ui.dirtyFileDraftsByKey["\(hostId)::\(store.activeCwd)::\(path)"] != nil
    }

    private func isTabLiveBusy(_ tab: OrbitSidePanelTab) -> Bool {
        switch tab.kind {
        case .sideQuestion:
            let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
            let agentId = store.activeScope?.agentId ?? ""
            let tk = tab.threadKey ?? "default"
            let key = store.sideQuestionStorageKey(hostId: hostId, agentId: agentId, threadKey: tk)
            return store.ui.sideQuestionStreamingByThreadKey[key] == true
        case .scripts:
            return store.activeWorkspaceScripts.contains(where: { $0.status == .running })
        default:
            return false
        }
    }

    private func quickCard(title: String, icon: String, kind: OrbitSidePanelTabKind, palette: OrbitPalette) -> some View {
        Button {
            store.openInspectorTab(kind, title: OrbitL10n.tr(title))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr(title))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func closeWorkbenchTab(_ tab: OrbitSidePanelTab) {
        if tab.kind == .terminal,
           let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId {
            let hasOtherTerminalTab = store.sidePanel.tabs.contains {
                $0.id != tab.id && $0.kind == .terminal
            }
            var candidateIds = Set<String>()
            if let targetId = tab.targetId, !targetId.isEmpty {
                candidateIds.insert(targetId)
            }
            if !hasOtherTerminalTab {
                if let hostTabs = store.ui.terminalTabsByHost[hostId] {
                    for slotTab in hostTabs where !slotTab.isDetached {
                        candidateIds.insert(slotTab.terminalId)
                    }
                }
                if let activeId = store.activeTerminalId, !activeId.isEmpty {
                    candidateIds.insert(activeId)
                }
                if candidateIds.isEmpty {
                    candidateIds.insert("slot-1")
                }
            }
            for termId in candidateIds {
                if !OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: termId) {
                    OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: termId)
                }
            }
        } else if tab.kind == .browser {
            let scopeOrHost = store.activeScope?.storageKey
                ?? store.fleet.selectedHostId
                ?? store.fleet.hosts.first?.hostId
                ?? ""
            OrbitMacBrowserSurfaceRegistry.shared.evict(surfaceKey: "\(scopeOrHost)::browser::\(tab.id)")
        }
        store.sidePanel.closeTab(id: tab.id)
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
                    .font(.system(size: 12.5))
                    .focused($omniboxFocused)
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
                        ForEach(matchedFiles.prefix(12), id: \.self) { path in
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
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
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
                title: OrbitL10n.tr("Side Q&A /btw"),
                subtitle: OrbitL10n.tr("Read-only side thread"),
                icon: "bubble.left.and.text.bubble.right",
                badge: store.isSideQuestionStreaming ? OrbitL10n.tr("Live") : nil,
                badgePositive: store.isSideQuestionStreaming
            ) {
                onDismissLaunchpad()
                store.openInspectorTab(.sideQuestion, title: "/btw")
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

    private func executeOmnibox(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        filteredTiles: [LaunchpadTile]
    ) {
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
        store.openInspectorTab(.sideQuestion, title: "/btw")
        guard let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else { return }
        let agentId = store.activeScope?.agentId ?? ""
        Task { @MainActor in
            await store.askSideQuestionScoped(
                hostId: hostId,
                agentId: agentId,
                threadKey: "default",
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

    private static func detectBrowserURL(from raw: String) -> String? {
        guard !raw.isEmpty, !raw.contains(where: \.isWhitespace) else { return nil }
        if raw.hasPrefix("https://") || raw.hasPrefix("http://") {
            return raw
        }
        if raw.hasPrefix(":"), let port = UInt16(raw.dropFirst()), port > 0 {
            return "http://127.0.0.1:\(port)"
        }
        if raw.lowercased().hasPrefix("localhost:") || raw.hasPrefix("127.0.0.1:") {
            return "http://\(raw)"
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
