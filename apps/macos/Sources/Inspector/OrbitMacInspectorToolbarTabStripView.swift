import AppKit
import OrbitAppleLogic
import SwiftUI

// MARK: - Lightweight Toolbar ↔ Inspector Action Bridge (Zero Extra @Observable Churn)

/// Coordinates tab-close dirty-file guards, batch closes, split toggling, and window focus
/// between the native 52pt `NSToolbar` Liquid Glass title capsule and `OrbitMacInspectorView`.
@MainActor
final class OrbitMacInspectorToolbarBridge {
    var onRequestCloseTab: ((OrbitSidePanelTab, _ unpinOnConfirm: Bool, _ unsplitOnConfirm: Bool) -> Void)?
    var onCloseOtherTabs: ((String) -> Void)?
    var onCloseTabsToRight: ((String) -> Void)?
    var onCloseAllUnpinned: (() -> Void)?
    var onToggleSplitPane: (() -> Void)?
    var onFocusInspector: (() -> Void)?
}

// MARK: - Native 52pt Unified Toolbar Liquid Glass Title Capsule (Xcode Jump-Bar / Tahoe Single Pill)

/// Single serene title capsule mounted directly inside macOS `NSToolbar` (right of
/// `workbenchTrackingSeparator`), mirroring the center Stage breadcrumb (`[A Title ⑂ branch]`):
/// - Zero nested pill-in-pill chrome or muddy inner boxes.
/// - Launchpad home displays `[square.grid.2x2  Launchpad]` with no close button.
/// - Any open workbench tab displays `[icon/avatar  Title  (▾)  ×]` directly on Tahoe Liquid Glass.
/// - When 2+ tabs are open, clicking the title opens a native macOS dropdown switcher menu.
struct OrbitMacInspectorToolbarTabStripView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let bridge: OrbitMacInspectorToolbarBridge
    var onRequestTitlebarZoom: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scopeKey = store.activeInspectorScope?.storageKey ?? "__draft__"
        let openTabs = store.sidePanel.tabs
        let activeTab = store.sidePanel.activeTab
        let secondaryTab = store.sidePanel.splitSecondaryTab
        let isLaunchpadVisible = openTabs.isEmpty
            || (store.workbench.isLaunchpadActiveByScopeKey[scopeKey] ?? false)
        let hasUnseenOtherTabs = openTabs.contains { tab in
            tab.id != activeTab?.id && store.sidePanel.unseenTabIDs.contains(tab.id)
        }

        Group {
            if isLaunchpadVisible {
                launchpadTitleContent(
                    openTabs: openTabs,
                    activeTab: activeTab,
                    secondaryTab: secondaryTab,
                    hasUnseenOtherTabs: hasUnseenOtherTabs,
                    scopeKey: scopeKey,
                    palette: palette
                )
            } else if let tab = activeTab {
                activeTabTitleContent(
                    tab: tab,
                    openTabs: openTabs,
                    secondaryTab: secondaryTab,
                    hasUnseenOtherTabs: hasUnseenOtherTabs,
                    scopeKey: scopeKey,
                    palette: palette
                )
            } else {
                launchpadTitleContent(
                    openTabs: openTabs,
                    activeTab: nil,
                    secondaryTab: nil,
                    hasUnseenOtherTabs: false,
                    scopeKey: scopeKey,
                    palette: palette
                )
            }
        }
        .frame(height: 28)
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
    }

    // MARK: - Launchpad Root Title (`[⊞ Launchpad]` or `[⊞ Launchpad ▾]` when tabs exist)

    @ViewBuilder
    private func launchpadTitleContent(
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?,
        hasUnseenOtherTabs: Bool,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        if openTabs.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr("Launchpad"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .contentShape(Capsule())
            .onTapGesture(count: 2) {
                onRequestTitlebarZoom()
            }
        } else {
            Menu {
                tabSwitcherMenuItems(
                    openTabs: openTabs,
                    activeTab: activeTab,
                    secondaryTab: secondaryTab,
                    isLaunchpadVisible: true,
                    scopeKey: scopeKey
                )
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Text(OrbitL10n.tr("Launchpad"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if hasUnseenOtherTabs {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5, height: 5)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.horizontal, 11)
                .frame(height: 28)
                .contentShape(Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help(OrbitL10n.tr("Switch Open Tabs"))
        }
    }

    // MARK: - Active Workbench Tab Title (`[icon Title (▾) ×]` — Zero Nested Pills)

    @ViewBuilder
    private func activeTabTitleContent(
        tab: OrbitSidePanelTab,
        openTabs: [OrbitSidePanelTab],
        secondaryTab: OrbitSidePanelTab?,
        hasUnseenOtherTabs: Bool,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        let hasMultipleTabs = openTabs.count > 1
        let isSplit = secondaryTab != nil && secondaryTab?.id != tab.id
        let isUnseen = store.sidePanel.unseenTabIDs.contains(tab.id)

        HStack(spacing: 5) {
            if hasMultipleTabs {
                Menu {
                    tabSwitcherMenuItems(
                        openTabs: openTabs,
                        activeTab: tab,
                        secondaryTab: secondaryTab,
                        isLaunchpadVisible: false,
                        scopeKey: scopeKey
                    )
                } label: {
                    titleLabel(
                        tab: tab,
                        isSplit: isSplit,
                        isUnseen: isUnseen,
                        showSwitcherChevron: true,
                        hasUnseenOtherTabs: hasUnseenOtherTabs,
                        palette: palette
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help(OrbitL10n.fmt("%@ — Switch Open Tabs (%d)", tab.title, openTabs.count))
            } else {
                titleLabel(
                    tab: tab,
                    isSplit: false,
                    isUnseen: isUnseen,
                    showSwitcherChevron: false,
                    hasUnseenOtherTabs: false,
                    palette: palette
                )
                .onTapGesture(count: 2) {
                    onRequestTitlebarZoom()
                }
                .help(tab.title)
            }

            if !tab.isPinned {
                OrbitToolbarTabCloseButton(
                    tooltip: openTabs.count == 1
                        ? OrbitL10n.tr("Back to Launchpad (⌘W)")
                        : OrbitL10n.tr("Close Tab (⌘W)"),
                    palette: palette
                ) {
                    requestClose(tab)
                }
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, tab.isPinned ? 11 : 7)
        .frame(height: 28)
        .contentShape(Capsule())
        .overlay(
            OrbitMiddleClickCatcher {
                if !tab.isPinned {
                    requestClose(tab)
                }
            }
        )
        .contextMenu {
            Button(tab.isPinned ? OrbitL10n.tr("Unpin Tab") : OrbitL10n.tr("Pin Tab")) {
                store.sidePanel.togglePinTab(id: tab.id)
            }
            Button(OrbitL10n.tr("Launchpad")) {
                store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = true
                bridge.onFocusInspector?()
            }
            Divider()
            Button(OrbitL10n.tr("Close Tab")) {
                requestClose(tab, unpinOnConfirm: tab.isPinned)
            }
            if openTabs.count > 1 {
                Button(OrbitL10n.tr("Close Other Tabs")) {
                    bridge.onCloseOtherTabs?(tab.id)
                }
                Button(OrbitL10n.tr("Close All Unpinned Tabs")) {
                    bridge.onCloseAllUnpinned?()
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
    private func titleLabel(
        tab: OrbitSidePanelTab,
        isSplit: Bool,
        isUnseen: Bool,
        showSwitcherChevron: Bool,
        hasUnseenOtherTabs: Bool,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 6) {
            if tab.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
            if tab.kind == .subagent || tab.kind == .peerSplit {
                OrbitInspectorTabAvatarView(store: store, tab: tab)
            } else {
                Image(systemName: OrbitMacInspectorView.iconName(for: tab))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
            }

            Text(tab.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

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
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }

            if showSwitcherChevron {
                HStack(spacing: 3) {
                    if hasUnseenOtherTabs {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5, height: 5)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
            }
        }
        .contentShape(Rectangle())
    }

    // MARK: - Native macOS Tab Switcher Menu (When 2+ Tabs Are Open)

    @ViewBuilder
    private func tabSwitcherMenuItems(
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?,
        isLaunchpadVisible: Bool,
        scopeKey: String
    ) -> some View {
        ForEach(openTabs) { item in
            let isCurrent = !isLaunchpadVisible && activeTab?.id == item.id
            let isSplitTab = !isLaunchpadVisible && secondaryTab?.id == item.id
            Button {
                store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                store.sidePanel.selectTab(id: item.id)
                store.workbench.focusedInspectorSlot = 0
                bridge.onFocusInspector?()
            } label: {
                let suffix = isSplitTab ? " · Split" : (item.isPinned ? " ★" : "")
                Label {
                    Text("\(item.title)\(suffix)")
                } icon: {
                    Image(systemName: isCurrent ? "checkmark" : OrbitMacInspectorView.iconName(for: item))
                }
            }
        }

        Divider()

        Button {
            store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = true
            bridge.onFocusInspector?()
        } label: {
            Label(OrbitL10n.tr("Launchpad"), systemImage: "square.grid.2x2")
        }

        if openTabs.count > 1 {
            Button {
                bridge.onToggleSplitPane?()
            } label: {
                Label(
                    secondaryTab != nil ? OrbitL10n.tr("Close Split Pane") : OrbitL10n.tr("Split Pane"),
                    systemImage: secondaryTab != nil ? "rectangle" : "rectangle.split.2x1"
                )
            }
        }

        Divider()

        Button {
            _ = store.reopenLastClosedSideTab()
            bridge.onFocusInspector?()
        } label: {
            Label(OrbitL10n.tr("Reopen Closed Tab"), systemImage: "arrow.uturn.backward")
        }

        if let current = activeTab, openTabs.count > 1 {
            Button {
                bridge.onCloseOtherTabs?(current.id)
            } label: {
                Label(OrbitL10n.tr("Close Other Tabs"), systemImage: "xmark.square")
            }
        }

        if openTabs.contains(where: { !$0.isPinned }) {
            Button {
                bridge.onCloseAllUnpinned?()
            } label: {
                Label(OrbitL10n.tr("Close All Unpinned Tabs"), systemImage: "xmark.rectangle")
            }
        }
    }

    private func requestClose(
        _ tab: OrbitSidePanelTab,
        unpinOnConfirm: Bool = false,
        unsplitOnConfirm: Bool = false
    ) {
        if let handler = bridge.onRequestCloseTab {
            handler(tab, unpinOnConfirm, unsplitOnConfirm)
        } else {
            if unpinOnConfirm && tab.isPinned {
                store.sidePanel.setTabPinned(false, id: tab.id)
            }
            store.sidePanel.closeTab(id: tab.id, keepOpenWhenEmpty: true)
            if store.sidePanel.tabs.isEmpty {
                let scopeKey = store.activeInspectorScope?.storageKey ?? "__draft__"
                store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = true
            }
        }
    }
}

/// Crisp hover-aware circular `×` button directly inside the Liquid Glass title capsule.
private struct OrbitToolbarTabCloseButton: View {
    let tooltip: String
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                .frame(width: 18, height: 18)
                .background(
                    isHovered ? Color.primary.opacity(0.08) : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .opacity(isHovered ? 1.0 : 0.65)
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .help(tooltip)
    }
}
