import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - SwiftUI Reparenting Bridge (Stable Across Placeholder -> Real `terminal_id` Upgrade & Host Changes)

struct OrbitTerminalSurfaceContainerBridge: NSViewRepresentable {
    let hostId: String
    let terminalId: String
    let slotFallback: UInt8
    let desktop: OrbitDesktopCore?
    let palette: OrbitPalette
    let fontSize: CGFloat
    let shouldAutoFocus: Bool
    let focusNonce: UInt64
    let onResizeSession: (UInt16, UInt16) -> Void
    let onOpenURL: (URL) -> Void
    let onOpenWorkspaceFile: (String, Int?, Int?) -> Void
    let onSendSelectionToComposer: (String) -> Void
    let onSearchShortcut: () -> Void
    let onZoomDeltaShortcut: (CGFloat) -> Void
    let onResetZoomShortcut: () -> Void
    let onSplitVerticalShortcut: () -> Void
    let onSplitHorizontalShortcut: () -> Void
    let onJumpOscBlockShortcut: (OrbitOsc133NavigationDirection) -> Void
    let onSwitchPaneFocusShortcut: (OrbitTerminalPaneFocusDirection) -> Void
    let onDidFocusTerminal: () -> Void
    let onSurfaceReady: (OrbitTerminalHostNSView) -> Void

    final class Coordinator {
        var lastHostId: String = ""
        var lastTerminalId: String = ""
        var lastAppliedFocusNonce: UInt64 = 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        mountSurface(in: container, coordinator: context.coordinator, isInitialMount: true)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        mountSurface(in: container, coordinator: context.coordinator, isInitialMount: false)
    }

    private func mountSurface(in container: NSView, coordinator: Coordinator, isInitialMount: Bool) {
        // Only migrate placeholder `"slot-N"` -> `"term_..."` within the SAME host!
        if coordinator.lastHostId == hostId,
           !coordinator.lastTerminalId.isEmpty,
           coordinator.lastTerminalId != terminalId,
           coordinator.lastTerminalId.hasPrefix("slot-"),
           !terminalId.hasPrefix("slot-") {
            _ = OrbitTerminalSurfaceRegistry.shared.migrateSurface(
                hostId: hostId,
                from: coordinator.lastTerminalId,
                to: terminalId
            )
        } else if !terminalId.hasPrefix("slot-") {
            let slotPlaceholder = "slot-\(slotFallback)"
            if OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: terminalId) == nil,
               OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: slotPlaceholder) != nil {
                _ = OrbitTerminalSurfaceRegistry.shared.migrateSurface(
                    hostId: hostId,
                    from: slotPlaceholder,
                    to: terminalId
                )
            }
        }
        coordinator.lastHostId = hostId
        coordinator.lastTerminalId = terminalId

        let surfaceView = OrbitTerminalSurfaceRegistry.shared.surface(
            hostId: hostId,
            terminalId: terminalId,
            slotFallback: slotFallback,
            desktop: desktop,
            isDark: palette.isDark,
            fontSize: fontSize,
            palette: palette
        )
        surfaceView.onResizeSession = onResizeSession
        surfaceView.onWriteSessionBytes = nil
        surfaceView.onOpenURL = onOpenURL
        surfaceView.onOpenWorkspaceFile = onOpenWorkspaceFile
        surfaceView.onSendSelectionToComposer = onSendSelectionToComposer
        surfaceView.onSearchShortcut = onSearchShortcut
        surfaceView.onZoomDeltaShortcut = onZoomDeltaShortcut
        surfaceView.onResetZoomShortcut = onResetZoomShortcut
        surfaceView.onSplitVerticalShortcut = onSplitVerticalShortcut
        surfaceView.onSplitHorizontalShortcut = onSplitHorizontalShortcut
        surfaceView.onJumpOscBlockShortcut = onJumpOscBlockShortcut
        surfaceView.onSwitchPaneFocusShortcut = onSwitchPaneFocusShortcut
        surfaceView.onDidFocusTerminal = onDidFocusTerminal

        if surfaceView.superview !== container {
            surfaceView.removeFromSuperview()
            surfaceView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(surfaceView)
            NSLayoutConstraint.activate([
                surfaceView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                surfaceView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                surfaceView.topAnchor.constraint(equalTo: container.topAnchor),
                surfaceView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }

        if shouldAutoFocus && (isInitialMount || coordinator.lastAppliedFocusNonce != focusNonce) {
            coordinator.lastAppliedFocusNonce = focusNonce
            surfaceView.autoFocusWhenMounted = true
            DispatchQueue.main.async {
                surfaceView.focusTerminal()
            }
        }

        onSurfaceReady(surfaceView)
    }
}

// MARK: - Draggable Terminal Split Sash (`0.2...0.8`, Double-Click Resets to `0.5`)

struct OrbitTerminalSplitSash: View {
    static let hitThickness: CGFloat = 7

    let axis: Axis
    let palette: OrbitPalette
    let totalSpan: CGFloat
    let currentRatio: Double
    let reduceMotion: Bool
    let onChangeRatio: (Double) -> Void

    var body: some View {
        OrbitInspectorSplitSash(
            axis: axis == .vertical ? .horizontal : .vertical,
            ratio: Binding(
                get: { currentRatio },
                set: { next in
                    onChangeRatio(OrbitTerminalSplitLayoutLogic.clampRatio(next))
                }
            ),
            containerLength: totalSpan,
            palette: palette,
            minRatio: 0.2,
            maxRatio: 0.8,
            defaultRatio: OrbitTerminalSplitLayoutLogic.defaultRatio,
            hitThickness: Self.hitThickness,
            tooltip: OrbitL10n.tr("Drag to resize terminal split · Double-click to reset")
        )
    }
}

// MARK: - Split Pane Layout Model

struct OrbitTerminalPaneEntry: Identifiable, Equatable, Sendable {
    let id: String
    var tabId: String
}

// MARK: - Multi-Slot Split Terminal Workbench View (*Orbital Quiet Precision*)

struct OrbitMacTerminalWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let terminalId: String?
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        terminalId: String? = nil,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.terminalId = terminalId ?? tab?.targetId
        self.tab = tab
        self.paneSlot = paneSlot
    }

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State var activeTabId: String? = nil
    @State var splitPanesByHost: [String: [OrbitTerminalPaneEntry]] = [:]
    @State var splitOrientation: OrbitTerminalSplitOrientation = .horizontal
    @State var focusedPaneId: String? = nil
    @State var lastFocusedTopPaneIndex: Int = 0
    @State var detachedRefreshNonce: Int = 0
    @State var terminalFocusNonce: UInt64 = 1
    @State var lastHandledTabFocusNonce: UInt64 = 0
    @State var isAttachPopoverOpen: Bool = false
    @State var confirmKillAllDetached: Bool = false
    @State var pendingCloseTab: OrbitMacTerminalTabItem? = nil
    @State var isStartingSlot: Bool = false

    // Draggable split ratios
    @State var primarySplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State var topRowSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State var bottomRowSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State var verticalGridSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio

    // Inline tab rename state
    @State var renamingTabId: String? = nil
    @State var renameDraftTitle: String = ""
    @State var renameInitialDisplayTitle: String = ""
    @FocusState var renameFieldFocused: Bool

    // In-terminal search state (`⌘F`)
    @State var isSearchOpen: Bool = false
    @State var searchQuery: String = ""
    @State var searchCaseSensitive: Bool = false
    @State var searchRegex: Bool = false
    @FocusState var searchFieldFocused: Bool

    @State var mountedSurfacesByKey: [String: OrbitTerminalHostNSView] = [:]

    static let maxSlots: Int = 8
    static let maxSplitPanes: Int = 4

    var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var effectiveHostId: String {
        scopeContext.hostId
    }

    var effectiveCwd: String {
        if let valid = scopeContext.validCwd { return valid }
        if !scopeContext.rawCwd.isEmpty { return scopeContext.rawCwd }
        return scopeContext.matchesActiveStoreHost(store) ? store.activeCwd : ""
    }

    var fontSizeDelta: CGFloat {
        get { preferences.terminalFontSizeDelta }
        nonmutating set { preferences.terminalFontSizeDelta = min(max(newValue, -4.0), 10.0) }
    }

    var effectiveFontSize: CGFloat {
        min(max(preferences.density.codeFontSize + preferences.terminalFontSizeDelta, 11.0), 24.0)
    }

    var hostTabs: [OrbitMacTerminalTabItem] {
        store.ui.terminalTabsByHost[effectiveHostId] ?? []
    }

    var currentHostSplitPanes: [OrbitTerminalPaneEntry] {
        splitPanesByHost[effectiveHostId] ?? []
    }

    func setSplitPanes(_ next: [OrbitTerminalPaneEntry], for hostId: String) {
        if next.isEmpty {
            splitPanesByHost.removeValue(forKey: hostId)
        } else {
            splitPanesByHost[hostId] = next
        }
    }

    var activeTab: OrbitMacTerminalTabItem? {
        if let activeTabId, let matched = hostTabs.first(where: { $0.id == activeTabId }) {
            return matched
        }
        if paneSlot > 0,
           let primaryActiveId = store.ui.activeTerminalIdByHost[effectiveHostId],
           let distinct = hostTabs.first(where: { $0.terminalId != primaryActiveId }) {
            return distinct
        }
        return hostTabs.first
    }

    /// Surviving daemon terminals from `hostDetail.terminals` that are not currently mounted or pending placeholder upgrade.
    var attachableDaemonTerminals: [FfiTerminalSummary] {
        guard let detail = store.fleet.hostDetailsById[effectiveHostId] else { return [] }
        let tabs = hostTabs
        let mountedIds = Set(tabs.map(\.terminalId))
        let hasUnreconciledPlaceholders = tabs.contains(where: { $0.terminalId.hasPrefix("slot-") })
        if hasUnreconciledPlaceholders && detail.terminals.count <= tabs.count {
            return []
        }
        return detail.terminals.filter { !mountedIds.contains($0.terminalId) }
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = effectiveHostId
        let terminalRevision = store.workbench.terminalRevisionByHost[hostId] ?? 0
        let daemonTerminalSignature = (store.fleet.hostDetailsById[hostId]?.terminals ?? [])
            .map(\.terminalId)
            .joined(separator: ",")

        VStack(spacing: 0) {
            terminalPaneHeader(palette: palette, hostId: hostId)

            if let closingTab = pendingCloseTab {
                let closingName = resolvedDisplayTitle(for: closingTab)
                OrbitInspectorInlineConfirmBar(
                    message: OrbitL10n.fmt("Close \"%@\"? Detach keeps the shell running in its shim.", closingName),
                    confirmTitle: OrbitL10n.tr("Kill Shell"),
                    secondaryActionTitle: OrbitL10n.tr("Detach Only"),
                    cancelTitle: OrbitL10n.tr("Cancel"),
                    isDestructive: true,
                    palette: palette,
                    onSecondaryAction: {
                        let target = closingTab
                        pendingCloseTab = nil
                        detachTabOnly(target)
                    },
                    onConfirm: {
                        pendingCloseTab = nil
                        Task { @MainActor in
                            await killAndRemoveTab(closingTab)
                        }
                    },
                    onCancel: {
                        pendingCloseTab = nil
                    }
                )
            }

            if isSearchOpen, let focusedTab = resolvedFocusedTab() {
                searchOverlayBar(palette: palette, hostId: hostId, tab: focusedTab)
                OrbitMacHairline()
            }

            if hostId.isEmpty {
                OrbitInspectorStateView(
                    kind: .empty,
                    systemImage: "terminal",
                    title: OrbitL10n.tr("Connect a host to open a terminal"),
                    palette: palette
                )
            } else if hostTabs.isEmpty {
                emptyTerminalLauncher(palette: palette, hostId: hostId)
            } else {
                splitPanesGrid(palette: palette, hostId: hostId)
            }
        }
        .onAppear {
            lastHandledTabFocusNonce = tab?.focusNonce ?? 0
            terminalFocusNonce &+= 1
        }
        .onDisappear {
            cleanupDetachedLocalStreamsOnPaneClose(hostId: hostId)
        }
        .onChange(of: hostId) { _, _ in
            resetTransientHostState()
        }
        .task(id: "\(hostId)::\(scopeContext.validCwd ?? "")::\(terminalId ?? "")::\(paneSlot)") {
            await bootstrapTabsIfNeeded(hostId: hostId)
            await reconcilePlaceholdersAndMigrateSurfaces(hostId: hostId)
        }
        .task(id: "term-reconcile::\(hostId)::\(terminalRevision)::\(daemonTerminalSignature)") {
            guard !hostId.isEmpty else { return }
            await reconcilePlaceholdersAndMigrateSurfaces(hostId: hostId)
        }
        .onChange(of: tab?.focusNonce ?? 0) { _, nextNonce in
            guard nextNonce != lastHandledTabFocusNonce else { return }
            lastHandledTabFocusNonce = nextNonce
            if let reqId = tab?.targetId, !reqId.isEmpty,
               let matched = hostTabs.first(where: { $0.terminalId == reqId }) {
                selectTab(matched)
            } else {
                requestFocusForActiveSurface(hostId: hostId)
            }
        }
        .onChange(of: store.workbench.inspectorFindFocusNonce) { _, _ in
            guard OrbitInspectorTabScopeContext.isSlotFocused(paneSlot: paneSlot, store: store) else { return }
            toggleSearch()
        }
        .onChange(of: effectiveFontSize) { _, nextSize in
            syncDetachedSurfacesTheme(palette: palette, fontSize: nextSize, hostId: hostId)
        }
        .onChange(of: palette) { _, nextPalette in
            syncDetachedSurfacesTheme(palette: nextPalette, fontSize: effectiveFontSize, hostId: hostId)
        }
    }

    // MARK: - Single 34pt Quiet Header (Aligned with Review & Files Chrome)

    @ViewBuilder
    private func terminalPaneHeader(palette: OrbitPalette, hostId: String) -> some View {
        let attachable = attachableDaemonTerminals
        let focusedTab = resolvedFocusedTab()
        let focusedIsDetached = focusedTab.map {
            $0.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: $0.terminalId)
        } ?? false
        let liveTitlesByTabId: [String: String] = Dictionary(
            uniqueKeysWithValues: hostTabs.compactMap { shellTab in
                guard let title = OrbitTerminalSurfaceRegistry.shared
                    .existingSurface(hostId: hostId, terminalId: shellTab.terminalId)?
                    .surfaceState.windowTitle,
                      !title.isEmpty else {
                    return nil
                }
                return (shellTab.id, title)
            }
        )
        let customRenamedIds = Set(hostTabs.filter(\.isCustomTitle).map(\.id))
        let duplicateIndices = OrbitTerminalTabDisplayLogic.duplicateIndicesByTabId(
            tabs: hostTabs,
            liveTitlesByTabId: liveTitlesByTabId,
            customRenamedIds: customRenamedIds
        )

        OrbitInspectorPaneHeader(palette: palette, height: 34) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(hostTabs) { shellTab in
                        let isSelected = shellTab.id == (focusedTab?.id ?? activeTab?.id)
                        let isPopped = shellTab.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId)
                        let isRenaming = renamingTabId == shellTab.id

                        OrbitTerminalTabPill(
                            hostId: hostId,
                            shellTab: shellTab,
                            totalTabCount: hostTabs.count,
                            duplicateIndex: duplicateIndices[shellTab.id],
                            isSelected: isSelected,
                            isPopped: isPopped,
                            isRenaming: isRenaming,
                            isCustomRenamed: shellTab.isCustomTitle,
                            renameDraftTitle: $renameDraftTitle,
                            renameFieldFocused: $renameFieldFocused,
                            palette: palette,
                            onSelect: { selectTab(shellTab) },
                            onBeginRename: { beginRenamingTab(shellTab) },
                            onCommitRename: { commitTabRename(tabId: shellTab.id, hostId: hostId) },
                            onCancelRename: { cancelTabRename() },
                            onRequestClose: { pendingCloseTab = shellTab }
                        )
                        .contextMenu {
                            Button {
                                beginRenamingTab(shellTab)
                            } label: {
                                Label(OrbitL10n.tr("Rename Tab…"), systemImage: "pencil")
                            }

                            Button {
                                toggleDetachWindow(hostId: hostId, tab: shellTab, palette: palette)
                            } label: {
                                Label(
                                    isPopped ? OrbitL10n.tr("Dock Back to Side Panel") : OrbitL10n.tr("Pop Out to Floating Window"),
                                    systemImage: isPopped ? "pip.exit" : "pip.enter"
                                )
                            }

                            Divider()

                            Button {
                                detachTabOnly(shellTab)
                            } label: {
                                Label(OrbitL10n.tr("Detach (Keep Shell Running)"), systemImage: "eject")
                            }

                            Button(role: .destructive) {
                                pendingCloseTab = shellTab
                            } label: {
                                Label(OrbitL10n.tr("Kill Shell"), systemImage: "trash")
                            }
                        }
                    }

                    if isStartingSlot {
                        OrbitMacActivitySpinner(.inline)
                            .frame(width: 24, height: 24)
                    } else {
                        OrbitInspectorIconButton(
                            systemName: "plus",
                            help: OrbitL10n.tr("New Terminal Shell"),
                            isDisabled: hostId.isEmpty || isStartingSlot || hostTabs.count >= Self.maxSlots,
                            iconSize: 11,
                            palette: palette
                        ) {
                            Task { @MainActor in
                                await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                            }
                        }
                    }
                }
            }
        } trailing: {
            if !attachable.isEmpty {
                OrbitTerminalBackgroundShellsButton(
                    count: attachable.count,
                    isOpen: isAttachPopoverOpen,
                    palette: palette
                ) {
                    confirmKillAllDetached = false
                    isAttachPopoverOpen.toggle()
                }
                .popover(isPresented: $isAttachPopoverOpen, arrowEdge: .bottom) {
                    attachTerminalsPopover(palette: palette, hostId: hostId, terminals: attachable)
                }
            }

            if let focusedTab, !hostId.isEmpty {
                OrbitInspectorIconButton(
                    systemName: focusedIsDetached ? "pip.exit" : "pip.enter",
                    help: focusedIsDetached ? OrbitL10n.tr("Dock Back to Side Panel") : OrbitL10n.tr("Pop Out to Floating Window"),
                    isActive: focusedIsDetached,
                    palette: palette
                ) {
                    toggleDetachWindow(hostId: hostId, tab: focusedTab, palette: palette)
                }
            }

            if !hostTabs.isEmpty {
                Menu {
                    if currentHostSplitPanes.count < Self.maxSplitPanes {
                        Button {
                            Task { @MainActor in
                                splitOrientation = .horizontal
                                await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                            }
                        } label: {
                            Label(OrbitL10n.tr("Split Right (⌘⇧D)"), systemImage: "rectangle.split.2x1")
                        }
                        Button {
                            Task { @MainActor in
                                splitOrientation = .vertical
                                await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                            }
                        } label: {
                            Label(OrbitL10n.tr("Split Down (⌘⌥D)"), systemImage: "rectangle.split.1x2")
                        }
                        Divider()
                    }

                    Button {
                        toggleSearch()
                    } label: {
                        Label(OrbitL10n.tr("Find in Terminal (⌘F)"), systemImage: "magnifyingglass")
                    }

                    Button {
                        if let focusedTab {
                            OrbitTerminalSurfaceRegistry.shared
                                .existingSurface(hostId: hostId, terminalId: focusedTab.terminalId)?
                                .clearDisplay()
                        }
                    } label: {
                        Label(OrbitL10n.tr("Clear Buffer (⌘K)"), systemImage: "eraser")
                    }

                    Divider()

                    Button(OrbitL10n.tr("Zoom In (⌘+)")) { adjustZoom(by: 1) }
                    Button(OrbitL10n.tr("Zoom Out (⌘-)")) { adjustZoom(by: -1) }
                    if fontSizeDelta != 0 {
                        Button(OrbitL10n.tr("Reset Zoom (⌘0)")) { fontSizeDelta = 0 }
                    }

                    if let focusedTab {
                        Divider()
                        Button {
                            detachTabOnly(focusedTab)
                        } label: {
                            Label(OrbitL10n.tr("Detach Shell"), systemImage: "eject")
                        }
                        Button(role: .destructive) {
                            pendingCloseTab = focusedTab
                        } label: {
                            Label(OrbitL10n.tr("Kill Shell"), systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Terminal Options"))
            }
        }
    }

    // MARK: - Background Shells Popover (Reconnect or Sweep Surviving Shim Sessions)

    @ViewBuilder
    private func attachTerminalsPopover(
        palette: OrbitPalette,
        hostId: String,
        terminals: [FfiTerminalSummary]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Background Shells"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text("\(terminals.count)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
                Spacer(minLength: 4)
                if terminals.count > 1 {
                    Button {
                        if confirmKillAllDetached {
                            let targets = terminals.map(\.terminalId)
                            confirmKillAllDetached = false
                            isAttachPopoverOpen = false
                            Task { @MainActor in
                                for termId in targets {
                                    await store.killTerminalSession(hostId: hostId, terminalId: termId)
                                }
                            }
                        } else {
                            confirmKillAllDetached = true
                        }
                    } label: {
                        Text(confirmKillAllDetached ? OrbitL10n.tr("Confirm Close All") : OrbitL10n.tr("Close All"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(confirmKillAllDetached ? palette.danger : palette.fgMuted)
                            .padding(.horizontal, 7)
                            .frame(height: 20)
                            .background(
                                confirmKillAllDetached ? palette.danger.opacity(0.11) : palette.subtleFill,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }

            Text(OrbitL10n.tr("Shells kept running in the background. Reconnect or close anytime."))
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
                .fixedSize(horizontal: false, vertical: true)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(terminals.enumerated()), id: \.element.terminalId) { idx, summary in
                        let displayName = OrbitTerminalTabDisplayLogic.displayTitle(
                            tabTitle: summary.title,
                            liveWindowTitle: nil,
                            cwd: summary.cwd,
                            slot: UInt8(min(idx + 1, 250)),
                            isCustomRenamed: false
                        )
                        HStack(spacing: 8) {
                            Circle()
                                .fill(palette.direct)
                                .frame(width: 5.5, height: 5.5)

                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(displayName)
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(OrbitPathLogic.shortPath(summary.cwd))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 6)

                            OrbitReviewHeaderCapsuleButton(
                                title: OrbitL10n.tr("Reconnect"),
                                palette: palette
                            ) {
                                attachExistingTerminal(hostId: hostId, summary: summary)
                                isAttachPopoverOpen = false
                            }

                            OrbitInspectorIconButton(
                                systemName: "trash",
                                help: OrbitL10n.tr("Kill Shell"),
                                hoverTint: palette.danger,
                                size: 22,
                                iconSize: 10.5,
                                palette: palette
                            ) {
                                Task { @MainActor in
                                    await store.killTerminalSession(hostId: hostId, terminalId: summary.terminalId)
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 230)
        }
        .padding(12)
        .frame(width: 304)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
        .onDisappear {
            confirmKillAllDetached = false
        }
    }

    // MARK: - In-Terminal Search Overlay Bar (320pt Narrow-Safe Regex Error Row)

    @ViewBuilder
    private func searchOverlayBar(palette: OrbitPalette, hostId: String, tab: OrbitMacTerminalTabItem) -> some View {
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: tab.terminalId)
        let surface = mountedSurfacesByKey[surfaceKey].flatMap { $0.isTornDown ? nil : $0 }
            ?? OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: tab.terminalId)
        let matchCount = surface?.surfaceState.searchMatchCount ?? 0
        let activeIdx = surface?.surfaceState.searchActiveIndex ?? 0
        let regexError = surface?.surfaceState.searchRegexError

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)

                TextField(OrbitL10n.tr("Find in terminal…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFieldFocused)
                    .onSubmit {
                        surface?.stepSearchMatch(delta: 1)
                    }
                    .onExitCommand {
                        closeSearchAndRefocusTerminal(hostId: hostId, tab: tab)
                    }
                    .onChange(of: searchQuery) { _, next in
                        surface?.updateSearch(query: next, caseSensitive: searchCaseSensitive, isRegex: searchRegex)
                    }

                if regexError == nil && !searchQuery.isEmpty {
                    Text(matchCount == 0 ? "0/0" : "\(activeIdx)/\(matchCount)")
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                        .foregroundStyle(matchCount == 0 ? palette.warning : palette.fgMuted)
                        .fixedSize()
                }

                Button {
                    searchCaseSensitive.toggle()
                    surface?.updateSearch(query: searchQuery, caseSensitive: searchCaseSensitive, isRegex: searchRegex)
                } label: {
                    Text("Aa")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(searchCaseSensitive ? palette.fgPrimary : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .frame(height: 20)
                        .background(searchCaseSensitive ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Case Sensitive"))

                Button {
                    searchRegex.toggle()
                    surface?.updateSearch(query: searchQuery, caseSensitive: searchCaseSensitive, isRegex: searchRegex)
                } label: {
                    Text(".*")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(searchRegex ? palette.fgPrimary : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .frame(height: 20)
                        .background(searchRegex ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Regular Expression"))

                Button {
                    surface?.stepSearchMatch(delta: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .disabled(matchCount == 0)

                Button {
                    surface?.stepSearchMatch(delta: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .disabled(matchCount == 0)

                Button {
                    closeSearchAndRefocusTerminal(hostId: hostId, tab: tab)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)

            if let regexError, !regexError.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Text(regexError)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
        }
        .background(palette.elevated)
    }
}

// MARK: - Quiet Hover-Aware Terminal Tab Pill & Background Shells Pill

private struct OrbitTerminalTabPill: View {
    let hostId: String
    let shellTab: OrbitMacTerminalTabItem
    let totalTabCount: Int
    let duplicateIndex: Int?
    let isSelected: Bool
    let isPopped: Bool
    let isRenaming: Bool
    let isCustomRenamed: Bool
    @Binding var renameDraftTitle: String
    var renameFieldFocused: FocusState<Bool>.Binding
    let palette: OrbitPalette
    let onSelect: () -> Void
    let onBeginRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void
    let onRequestClose: () -> Void

    @State private var isHovered: Bool = false
    @State private var isCloseHovered: Bool = false

    private var dotColor: Color {
        if let surface = OrbitTerminalSurfaceRegistry.shared.existingSurface(
            hostId: hostId,
            terminalId: shellTab.terminalId
        ), case .disconnected = surface.surfaceState.streamStatus {
            return palette.warning
        }
        return isSelected ? palette.direct : palette.fgFaint.opacity(0.7)
    }

    private var showsCloseButton: Bool {
        guard !isRenaming else { return false }
        return isHovered || (totalTabCount > 1 && isSelected)
    }

    var body: some View {
        HStack(spacing: 5) {
            if isPopped {
                Image(systemName: "macwindow")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
            }

            if isRenaming {
                TextField("", text: $renameDraftTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(minWidth: 56, maxWidth: 136)
                    .focused(renameFieldFocused)
                    .onSubmit { onCommitRename() }
                    .onExitCommand { onCancelRename() }
                    .onChange(of: renameFieldFocused.wrappedValue) { _, focused in
                        if !focused && isRenaming {
                            onCommitRename()
                        }
                    }
            } else {
                Button(action: onSelect) {
                    OrbitTerminalTabTitleLabel(
                        hostId: hostId,
                        shellTab: shellTab,
                        duplicateIndex: duplicateIndex,
                        isCustomRenamed: isCustomRenamed,
                        isSelected: isSelected,
                        palette: palette
                    )
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded {
                        onBeginRename()
                    }
                )
            }

            if showsCloseButton {
                Button(action: onRequestClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isCloseHovered ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 14, height: 14)
                        .background(
                            isCloseHovered ? palette.hairline : Color.clear,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Detach or Kill Shell"))
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
                    if isCloseHovered != hovering { isCloseHovered = hovering }
                }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, showsCloseButton ? 5 : 9)
        .frame(height: 22)
        .background(
            isSelected
                ? palette.activeRowFill
                : (isHovered ? palette.subtleFill.opacity(0.75) : Color.clear),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isRenaming
                        ? palette.borderStrong
                        : (isSelected ? palette.hairline : Color.clear),
                    lineWidth: 0.5
                )
        )
        .contentShape(Capsule())
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
            if isHovered != hovering { isHovered = hovering }
        }
    }
}

private struct OrbitTerminalBackgroundShellsButton: View {
    let count: Int
    let isOpen: Bool
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(palette.direct)
                    .frame(width: 5, height: 5)
                Text(OrbitL10n.fmt("Background %d", count))
                    .font(.system(size: 11, weight: isOpen ? .semibold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(isOpen || isHovered ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                isOpen
                    ? palette.activeRowFill
                    : (isHovered ? palette.activeRowFill.opacity(0.8) : palette.subtleFill.opacity(0.75)),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(palette.hairline.opacity(0.75), lineWidth: 0.5)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(OrbitL10n.tr("Reconnect or manage terminals running in the background"))
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
            if isHovered != hovering { isHovered = hovering }
        }
    }
}
