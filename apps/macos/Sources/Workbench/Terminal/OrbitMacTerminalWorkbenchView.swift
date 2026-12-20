import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - SwiftUI Reparenting Bridge (Stable Across Placeholder -> Real `terminal_id` Upgrade)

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
        // If this tab's `terminalId` upgraded from `"slot-N"` to `"term_..."`, migrate the cached surface first!
        if !coordinator.lastTerminalId.isEmpty,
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

private struct OrbitTerminalPaneEntry: Identifiable, Equatable, Sendable {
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

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeTabId: String? = nil
    @State private var splitPanes: [OrbitTerminalPaneEntry] = []
    @State private var splitOrientation: OrbitTerminalSplitOrientation = .horizontal
    @State private var focusedPaneId: String? = nil
    @State private var lastFocusedTopPaneIndex: Int = 0
    @State private var detachedRefreshNonce: Int = 0
    @State private var terminalFocusNonce: UInt64 = 1
    @State private var lastHandledTabFocusNonce: UInt64 = 0
    @State private var isAttachPopoverOpen: Bool = false
    @State private var pendingCloseTab: OrbitMacTerminalTabItem? = nil
    @State private var isStartingSlot: Bool = false

    // Draggable split ratios
    @State private var primarySplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State private var topRowSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State private var bottomRowSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State private var verticalGridSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio

    // Inline tab rename state
    @State private var renamingTabId: String? = nil
    @State private var renameDraftTitle: String = ""
    @State private var customRenamedTabIds: Set<String> = []
    @FocusState private var renameFieldFocused: Bool

    // In-terminal search state (`⌘F`)
    @State private var isSearchOpen: Bool = false
    @State private var searchQuery: String = ""
    @State private var searchCaseSensitive: Bool = false
    @State private var searchRegex: Bool = false
    @FocusState private var searchFieldFocused: Bool

    @State private var mountedSurfacesByKey: [String: OrbitTerminalHostNSView] = [:]

    private static let maxSlots: Int = 8
    private static let maxSplitPanes: Int = 4

    private var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var effectiveHostId: String {
        scopeContext.hostId
    }

    private var effectiveCwd: String {
        scopeContext.validCwd ?? store.activeCwd
    }

    private var fontSizeDelta: CGFloat {
        get { preferences.terminalFontSizeDelta }
        nonmutating set { preferences.terminalFontSizeDelta = min(max(newValue, -4.0), 10.0) }
    }

    private var effectiveFontSize: CGFloat {
        min(max(preferences.density.codeFontSize + preferences.terminalFontSizeDelta, 11.0), 24.0)
    }

    private var hostTabs: [OrbitMacTerminalTabItem] {
        store.ui.terminalTabsByHost[effectiveHostId] ?? []
    }

    private var activeTab: OrbitMacTerminalTabItem? {
        if let activeTabId, let matched = hostTabs.first(where: { $0.id == activeTabId }) {
            return matched
        }
        return hostTabs.first
    }

    /// Surviving daemon terminals from `hostDetail.terminals` that are not currently mounted or pending placeholder upgrade.
    private var attachableDaemonTerminals: [FfiTerminalSummary] {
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
                OrbitInspectorInlineConfirmBar(
                    message: OrbitL10n.fmt("Close \"%@\"? Detach keeps the shell running in its shim.", closingTab.title),
                    confirmTitle: OrbitL10n.tr("Kill Shell"),
                    cancelTitle: OrbitL10n.tr("Cancel"),
                    isDestructive: true,
                    palette: palette,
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
                HStack(spacing: 8) {
                    Text(OrbitL10n.tr("Or keep it alive in the background:"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button(OrbitL10n.tr("Detach Only")) {
                        let target = closingTab
                        pendingCloseTab = nil
                        detachTabOnly(target)
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                .background(palette.elevated)
                OrbitMacHairline()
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
        .task(id: "\(hostId)::\(scopeContext.validCwd ?? "")::\(terminalId ?? "")") {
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

    // MARK: - Single 36pt Quiet Header

    @ViewBuilder
    private func terminalPaneHeader(palette: OrbitPalette, hostId: String) -> some View {
        let attachable = attachableDaemonTerminals
        let focusedTab = resolvedFocusedTab()
        let focusedIsDetached = focusedTab.map {
            $0.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: $0.terminalId)
        } ?? false

        OrbitInspectorPaneHeader(palette: palette) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(hostTabs) { shellTab in
                        let isSelected = shellTab.id == (focusedTab?.id ?? activeTab?.id)
                        let isPopped = shellTab.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId)
                        let isRenaming = renamingTabId == shellTab.id

                        HStack(spacing: 5) {
                            Image(systemName: isPopped ? "macwindow" : "terminal")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)

                            if isRenaming {
                                TextField("", text: $renameDraftTitle)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .frame(minWidth: 56, maxWidth: 130)
                                    .focused($renameFieldFocused)
                                    .onSubmit {
                                        commitTabRename(tabId: shellTab.id, hostId: hostId)
                                    }
                                    .onExitCommand {
                                        cancelTabRename()
                                    }
                                    .onChange(of: renameFieldFocused) { _, focused in
                                        if !focused && renamingTabId == shellTab.id {
                                            commitTabRename(tabId: shellTab.id, hostId: hostId)
                                        }
                                    }
                            } else {
                                Button {
                                    selectTab(shellTab)
                                } label: {
                                    OrbitTerminalTabTitleLabel(
                                        hostId: hostId,
                                        shellTab: shellTab,
                                        isCustomRenamed: customRenamedTabIds.contains(shellTab.id),
                                        isSelected: isSelected,
                                        palette: palette
                                    )
                                }
                                .buttonStyle(.plain)
                                .simultaneousGesture(
                                    TapGesture(count: 2).onEnded {
                                        beginRenamingTab(shellTab)
                                    }
                                )
                            }

                            Button {
                                pendingCloseTab = shellTab
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgFaint)
                                    .frame(width: 14, height: 14)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Detach or Kill Shell"))
                        }
                        .padding(.leading, 8)
                        .padding(.trailing, 5)
                        .frame(height: 24)
                        .background(
                            isSelected ? palette.activeRowFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isRenaming ? palette.borderStrong : (isSelected ? palette.borderDefault : Color.clear),
                                    lineWidth: 0.5
                                )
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
                                    systemImage: isPopped ? "rectangle.inset.bottomright.filled" : "macwindow.badge.plus"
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

                    Button {
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                        }
                    } label: {
                        if isStartingSlot {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 24, height: 24)
                        } else {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 24, height: 24)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(hostId.isEmpty || isStartingSlot || hostTabs.count >= Self.maxSlots)
                    .help(OrbitL10n.tr("New Terminal Shell"))
                }
            }
        } trailing: {
            if !attachable.isEmpty {
                Button {
                    isAttachPopoverOpen.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(palette.direct)
                            .frame(width: 5, height: 5)
                        Text(OrbitL10n.fmt("Attach (%d)", attachable.count))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $isAttachPopoverOpen, arrowEdge: .bottom) {
                    attachTerminalsPopover(palette: palette, hostId: hostId, terminals: attachable)
                }
            }

            if let focusedTab, !hostId.isEmpty {
                OrbitInspectorIconButton(
                    systemName: focusedIsDetached ? "rectangle.inset.bottomright.filled" : "macwindow.badge.plus",
                    help: focusedIsDetached ? OrbitL10n.tr("Dock Back to Side Panel") : OrbitL10n.tr("Pop Out to Floating Window"),
                    isActive: focusedIsDetached,
                    palette: palette
                ) {
                    toggleDetachWindow(hostId: hostId, tab: focusedTab, palette: palette)
                }
            }

            if !hostTabs.isEmpty {
                Menu {
                    if splitPanes.count < Self.maxSplitPanes {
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
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Terminal Options"))
            }
        }
    }

    // MARK: - Attach Surviving Shims Popover (<= 280pt)

    @ViewBuilder
    private func attachTerminalsPopover(
        palette: OrbitPalette,
        hostId: String,
        terminals: [FfiTerminalSummary]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(OrbitL10n.tr("Detached Shells"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Text("\(terminals.count)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
            }

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(terminals, id: \.terminalId) { summary in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(summary.title.isEmpty ? summary.terminalId : summary.title)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(OrbitPathLogic.shortPath(summary.cwd))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Button(OrbitL10n.tr("Attach")) {
                                attachExistingTerminal(hostId: hostId, summary: summary)
                                isAttachPopoverOpen = false
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)

                            Button {
                                Task { @MainActor in
                                    await store.killTerminalSession(hostId: hostId, terminalId: summary.terminalId)
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.danger)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Kill Shell"))
                        }
                        .padding(8)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    // MARK: - In-Terminal Search Overlay Bar

    @ViewBuilder
    private func searchOverlayBar(palette: OrbitPalette, hostId: String, tab: OrbitMacTerminalTabItem) -> some View {
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: tab.terminalId)
        let surface = mountedSurfacesByKey[surfaceKey]
            ?? OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: tab.terminalId)
        let matchCount = surface?.surfaceState.searchMatchCount ?? 0
        let activeIdx = surface?.surfaceState.searchActiveIndex ?? 0
        let regexError = surface?.surfaceState.searchRegexError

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

            if let regexError {
                Text(regexError)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.danger)
                    .lineLimit(1)
            } else if !searchQuery.isEmpty {
                Text(matchCount == 0 ? "0/0" : "\(activeIdx)/\(matchCount)")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(matchCount == 0 ? palette.warning : palette.fgMuted)
            }

            Button {
                searchCaseSensitive.toggle()
                surface?.updateSearch(query: searchQuery, caseSensitive: searchCaseSensitive, isRegex: searchRegex)
            } label: {
                Text("Aa")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(searchCaseSensitive ? palette.fgPrimary : palette.fgMuted)
                    .padding(.horizontal, 5)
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
                    .padding(.horizontal, 5)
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
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(palette.elevated)
    }

    // MARK: - Resizable Split Panes Grid

    private func resolvedValidPanes() -> [OrbitTerminalPaneEntry] {
        let filtered = splitPanes.filter { entry in
            hostTabs.contains(where: { $0.id == entry.tabId })
        }
        if !filtered.isEmpty { return filtered }
        if let active = activeTab {
            return [OrbitTerminalPaneEntry(id: "pane-\(active.id)", tabId: active.id)]
        }
        return []
    }

    @ViewBuilder
    private func splitPanesGrid(palette: OrbitPalette, hostId: String) -> some View {
        let validPanes = resolvedValidPanes()
        let sashThickness = OrbitTerminalSplitSash.hitThickness

        switch validPanes.count {
        case 0:
            emptyTerminalLauncher(palette: palette, hostId: hostId)

        case 1:
            if let shellTab = hostTabs.first(where: { $0.id == validPanes[0].tabId }) {
                terminalPaneCard(
                    palette: palette,
                    hostId: hostId,
                    pane: validPanes[0],
                    paneIndex: 0,
                    tab: shellTab,
                    showSplitChrome: false
                )
            }

        case 2:
            GeometryReader { proxy in
                let ratio = OrbitTerminalSplitLayoutLogic.clampRatio(primarySplitRatio)
                if splitOrientation == .horizontal {
                    let usableW = max(120, proxy.size.width - sashThickness)
                    let firstW = max(60, usableW * CGFloat(ratio))
                    let secondW = max(60, usableW - firstW)
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: firstW, height: proxy.size.height)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: ratio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { primarySplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: proxy.size.height)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: secondW, height: proxy.size.height)
                    }
                } else {
                    let usableH = max(120, proxy.size.height - sashThickness)
                    let firstH = max(60, usableH * CGFloat(ratio))
                    let secondH = max(60, usableH - firstH)
                    VStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: proxy.size.width, height: firstH)
                        OrbitTerminalSplitSash(
                            axis: .horizontal,
                            palette: palette,
                            totalSpan: usableH,
                            currentRatio: ratio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { primarySplitRatio = $0 }
                        )
                        .frame(width: proxy.size.width, height: sashThickness)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: proxy.size.width, height: secondH)
                    }
                }
            }

        case 3:
            GeometryReader { proxy in
                let vRatio = OrbitTerminalSplitLayoutLogic.clampRatio(verticalGridSplitRatio)
                let topRatio = OrbitTerminalSplitLayoutLogic.clampRatio(topRowSplitRatio)
                let usableH = max(120, proxy.size.height - sashThickness)
                let topH = max(60, usableH * CGFloat(vRatio))
                let bottomH = max(60, usableH - topH)
                let usableW = max(120, proxy.size.width - sashThickness)
                let topLeftW = max(60, usableW * CGFloat(topRatio))
                let topRightW = max(60, usableW - topLeftW)

                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topLeftW, height: topH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: topRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { topRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: topH)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topRightW, height: topH)
                    }
                    .frame(width: proxy.size.width, height: topH)

                    OrbitTerminalSplitSash(
                        axis: .horizontal,
                        palette: palette,
                        totalSpan: usableH,
                        currentRatio: vRatio,
                        reduceMotion: reduceMotion,
                        onChangeRatio: { verticalGridSplitRatio = $0 }
                    )
                    .frame(width: proxy.size.width, height: sashThickness)

                    paneByEntry(validPanes[2], paneIndex: 2, palette: palette, hostId: hostId, showSplitChrome: true)
                        .frame(width: proxy.size.width, height: bottomH)
                }
            }

        default:
            GeometryReader { proxy in
                let vRatio = OrbitTerminalSplitLayoutLogic.clampRatio(verticalGridSplitRatio)
                let topRatio = OrbitTerminalSplitLayoutLogic.clampRatio(topRowSplitRatio)
                let bottomRatio = OrbitTerminalSplitLayoutLogic.clampRatio(bottomRowSplitRatio)
                let usableH = max(120, proxy.size.height - sashThickness)
                let topH = max(60, usableH * CGFloat(vRatio))
                let bottomH = max(60, usableH - topH)
                let usableW = max(120, proxy.size.width - sashThickness)
                let topLeftW = max(60, usableW * CGFloat(topRatio))
                let topRightW = max(60, usableW - topLeftW)
                let bottomLeftW = max(60, usableW * CGFloat(bottomRatio))
                let bottomRightW = max(60, usableW - bottomLeftW)

                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topLeftW, height: topH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: topRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { topRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: topH)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topRightW, height: topH)
                    }
                    .frame(width: proxy.size.width, height: topH)

                    OrbitTerminalSplitSash(
                        axis: .horizontal,
                        palette: palette,
                        totalSpan: usableH,
                        currentRatio: vRatio,
                        reduceMotion: reduceMotion,
                        onChangeRatio: { verticalGridSplitRatio = $0 }
                    )
                    .frame(width: proxy.size.width, height: sashThickness)

                    HStack(spacing: 0) {
                        paneByEntry(validPanes[2], paneIndex: 2, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: bottomLeftW, height: bottomH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: bottomRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { bottomRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: bottomH)
                        paneByEntry(validPanes[3], paneIndex: 3, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: bottomRightW, height: bottomH)
                    }
                    .frame(width: proxy.size.width, height: bottomH)
                }
            }
        }
    }

    @ViewBuilder
    private func paneByEntry(
        _ entry: OrbitTerminalPaneEntry,
        paneIndex: Int,
        palette: OrbitPalette,
        hostId: String,
        showSplitChrome: Bool
    ) -> some View {
        if let shellTab = hostTabs.first(where: { $0.id == entry.tabId }) {
            terminalPaneCard(
                palette: palette,
                hostId: hostId,
                pane: entry,
                paneIndex: paneIndex,
                tab: shellTab,
                showSplitChrome: showSplitChrome
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func terminalPaneCard(
        palette: OrbitPalette,
        hostId: String,
        pane: OrbitTerminalPaneEntry,
        paneIndex: Int,
        tab shellTab: OrbitMacTerminalTabItem,
        showSplitChrome: Bool
    ) -> some View {
        let isFocused = (focusedPaneId == pane.id) || (focusedPaneId == nil && activeTabId == shellTab.id)
        let isDetached = shellTab.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId)
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: shellTab.terminalId)
        let existingSurface = mountedSurfacesByKey[surfaceKey]
            ?? OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: shellTab.terminalId)

        VStack(spacing: 0) {
            if showSplitChrome {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isFocused ? palette.direct : palette.fgFaint)
                        .frame(width: 6, height: 6)
                    Text("\(shellTab.title) · #\(shellTab.slot)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isFocused ? palette.fgPrimary : palette.fgMuted)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        closeSplitPane(pane.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Close Split Pane"))
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(isFocused ? palette.activeRowFill : palette.drawer)
                .contentShape(Rectangle())
                .onTapGesture {
                    markPaneFocused(pane: pane, paneIndex: paneIndex, tab: shellTab, focusResponder: true)
                }
                OrbitMacHairline()
            }

            if let existingSurface {
                OrbitTerminalSurfaceStatusStrip(
                    surface: existingSurface,
                    palette: palette,
                    onSendToComposer: { snippet in
                        appendSnippetToComposer(snippet)
                    },
                    onRerunCommand: { cmd in
                        existingSurface.runCommandLine(cmd)
                    }
                )
            }

            if isDetached {
                VStack(spacing: 10) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Terminal is popped out in a floating window"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Button(OrbitL10n.tr("Dock Back to Side Panel")) {
                        dockBackWindow(hostId: hostId, terminalId: shellTab.terminalId)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                OrbitTerminalSurfaceContainerBridge(
                    hostId: hostId,
                    terminalId: shellTab.terminalId,
                    slotFallback: shellTab.slot,
                    desktop: store.desktopBridge,
                    palette: palette,
                    fontSize: effectiveFontSize,
                    shouldAutoFocus: isFocused && !isSearchOpen && renamingTabId == nil,
                    focusNonce: terminalFocusNonce,
                    onResizeSession: { cols, rows in
                        store.resizeTerminalSession(hostId: hostId, terminalId: shellTab.terminalId, cols: cols, rows: rows)
                    },
                    onOpenURL: { url in
                        guard url.user == nil,
                              url.password == nil,
                              let scheme = url.scheme?.lowercased(),
                              scheme == "http" || scheme == "https",
                              let host = url.host, !host.isEmpty else {
                            store.showToast(OrbitL10n.tr("Blocked untrusted terminal URL"), style: .warning)
                            return
                        }
                        if OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                            scopeContext.openInspectorTab(
                                .browser,
                                title: host,
                                targetId: url.absoluteString,
                                store: store
                            )
                        } else if let safeExternalURL = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(url.absoluteString),
                                  safeExternalURL.user == nil,
                                  safeExternalURL.password == nil {
                            NSWorkspace.shared.open(safeExternalURL)
                        } else {
                            store.showToast(OrbitL10n.tr("Blocked untrusted terminal URL"), style: .warning)
                        }
                    },
                    onOpenWorkspaceFile: { path, line, col in
                        scopeContext.openFileAtLocation(
                            path: path,
                            line: line,
                            column: col,
                            store: store
                        )
                    },
                    onSendSelectionToComposer: { snippet in
                        appendSnippetToComposer(snippet)
                    },
                    onSearchShortcut: {
                        toggleSearch()
                    },
                    onZoomDeltaShortcut: { delta in
                        adjustZoom(by: delta)
                    },
                    onResetZoomShortcut: {
                        fontSizeDelta = 0
                    },
                    onSplitVerticalShortcut: {
                        guard splitPanes.count < Self.maxSplitPanes else { return }
                        splitOrientation = .horizontal
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    },
                    onSplitHorizontalShortcut: {
                        guard splitPanes.count < Self.maxSplitPanes else { return }
                        splitOrientation = .vertical
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    },
                    onJumpOscBlockShortcut: { dir in
                        OrbitTerminalSurfaceRegistry.shared
                            .existingSurface(hostId: hostId, terminalId: shellTab.terminalId)?
                            .jumpToOscBlock(direction: dir)
                    },
                    onSwitchPaneFocusShortcut: { dir in
                        switchSplitPaneFocus(direction: dir, fromPaneId: pane.id, hostId: hostId)
                    },
                    onDidFocusTerminal: {
                        markPaneFocused(pane: pane, paneIndex: paneIndex, tab: shellTab, focusResponder: false)
                    },
                    onSurfaceReady: { ready in
                        if mountedSurfacesByKey[surfaceKey] !== ready {
                            DispatchQueue.main.async {
                                mountedSurfacesByKey[surfaceKey] = ready
                            }
                        }
                    }
                )
                // Key by stable `shellTab.id` so `"slot-1"` -> `"term_..."` upgrades never tear down the NSView!
                .id("\(hostId)::tab-\(shellTab.id)::\(detachedRefreshNonce)")
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded {
                    markPaneFocused(pane: pane, paneIndex: paneIndex, tab: shellTab, focusResponder: false)
                })
            }
        }
        .overlay {
            if showSplitChrome && isFocused {
                Rectangle()
                    .strokeBorder(palette.borderStrong, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func emptyTerminalLauncher(palette: OrbitPalette, hostId: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 24))
                .foregroundStyle(palette.fgMuted)
            Text(OrbitL10n.tr("No active terminal shells"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Text(OrbitL10n.tr("Launch a persistent detached shim shell with full ANSI & VT100 support."))
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            Button {
                Task { @MainActor in
                    await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                }
            } label: {
                Label(OrbitL10n.tr("New Shell"), systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isStartingSlot)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Placeholder -> Real Daemon `terminal_id` Reconciliation & Clean Teardown

    private func reconcilePlaceholdersAndMigrateSurfaces(hostId: String) async {
        guard !hostId.isEmpty else { return }
        let beforeTabs = store.ui.terminalTabsByHost[hostId] ?? []
        var placeholderBySlot: [UInt8: String] = [:]
        for item in beforeTabs where item.terminalId.hasPrefix("slot-") {
            placeholderBySlot[item.slot] = item.terminalId
        }

        if !placeholderBySlot.isEmpty {
            await store.reconcileTerminalPlaceholders(forHostId: hostId)
        }

        var afterTabs = store.ui.terminalTabsByHost[hostId] ?? []
        for item in afterTabs where !item.terminalId.hasPrefix("slot-") {
            if let oldPlaceholder = placeholderBySlot[item.slot], oldPlaceholder != item.terminalId {
                if let migrated = OrbitTerminalSurfaceRegistry.shared.migrateSurface(
                    hostId: hostId,
                    from: oldPlaceholder,
                    to: item.terminalId
                ) {
                    let oldKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: oldPlaceholder)
                    let newKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: item.terminalId)
                    mountedSurfacesByKey.removeValue(forKey: oldKey)
                    mountedSurfacesByKey[newKey] = migrated
                }
            }
        }

        // Deduplicate any accidental duplicate `terminalId` entries created during placeholder promotion
        var seenTermIds = Set<String>()
        var deduped: [OrbitMacTerminalTabItem] = []
        var changed = false
        for item in afterTabs {
            if seenTermIds.insert(item.terminalId).inserted {
                deduped.append(item)
            } else {
                changed = true
            }
        }

        // Prune non-placeholder entries that were killed externally on the daemon
        if let detail = store.fleet.hostDetailsById[hostId], !detail.terminals.isEmpty || placeholderBySlot.isEmpty {
            let liveDaemonIds = Set(detail.terminals.map(\.terminalId))
            if !liveDaemonIds.isEmpty {
                let filtered = deduped.filter { item in
                    item.terminalId.hasPrefix("slot-") || liveDaemonIds.contains(item.terminalId)
                }
                if filtered.count != deduped.count {
                    for removed in deduped where !filtered.contains(where: { $0.id == removed.id }) {
                        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: removed.terminalId)
                    }
                    deduped = filtered
                    changed = true
                }
            }
        }

        if changed {
            afterTabs = deduped
            store.ui.terminalTabsByHost[hostId] = afterTabs
            if let curId = activeTabId, !afterTabs.contains(where: { $0.id == curId }) {
                activeTabId = afterTabs.first?.id
            }
        }
    }

    private func cleanupDetachedLocalStreamsOnPaneClose(hostId: String) {
        guard !hostId.isEmpty else { return }
        // Check ALL live session scopes (not only `store.sidePanel.tabs`, which has already switched to
        // Session B when `.onDisappear` fires!) so switching sessions never destroys Session A's scrollback.
        let anyScopeHasTerminalOnHost = store.sidePanel.model.scopes.contains { entry in
            entry.value.tabs.contains { tabItem in
                tabItem.kind == .terminal && (tabItem.hostId ?? entry.key.hostId) == hostId
            }
        }
        let activeScopeHasTerminal = store.sidePanel.tabs.contains(where: { $0.kind == .terminal })
            || store.sidePanel.splitSecondaryTab?.kind == .terminal
        guard !anyScopeHasTerminalOnHost && !activeScopeHasTerminal else { return }

        // Close non-popped-out local byte streams so idle background threads exit cleanly
        // while keeping `orbit shim` processes alive on the daemon!
        let tabs = store.ui.terminalTabsByHost[hostId] ?? []
        for item in tabs where !OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: item.terminalId) {
            OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: item.terminalId)
        }
    }

    private func requestFocusForActiveSurface(hostId: String) {
        terminalFocusNonce &+= 1
        if let target = resolvedFocusedTab() {
            OrbitTerminalSurfaceRegistry.shared
                .existingSurface(hostId: hostId, terminalId: target.terminalId)?
                .focusTerminal()
        }
    }

    private func closeSearchAndRefocusTerminal(hostId: String, tab: OrbitMacTerminalTabItem) {
        OrbitTerminalSurfaceRegistry.shared
            .existingSurface(hostId: hostId, terminalId: tab.terminalId)?
            .clearSearch()
        isSearchOpen = false
        requestFocusForActiveSurface(hostId: hostId)
    }

    // MARK: - Slot, Rename, Split Focus & Detached Sync Lifecycle Actions

    private func markPaneFocused(
        pane: OrbitTerminalPaneEntry,
        paneIndex: Int,
        tab shellTab: OrbitMacTerminalTabItem,
        focusResponder: Bool
    ) {
        store.workbench.isInspectorFocused = true
        store.workbench.focusedInspectorSlot = paneSlot
        focusedPaneId = pane.id
        activeTabId = shellTab.id
        store.ui.activeTerminalIdByHost[shellTab.hostId] = shellTab.terminalId
        if paneIndex == 0 || paneIndex == 1 {
            lastFocusedTopPaneIndex = paneIndex
        }
        if focusResponder {
            terminalFocusNonce &+= 1
            OrbitTerminalSurfaceRegistry.shared
                .existingSurface(hostId: shellTab.hostId, terminalId: shellTab.terminalId)?
                .focusTerminal()
        }
    }

    private func switchSplitPaneFocus(
        direction: OrbitTerminalPaneFocusDirection,
        fromPaneId: String,
        hostId: String
    ) {
        let validPanes = resolvedValidPanes()
        guard validPanes.count > 1 else { return }
        let currentIdx = validPanes.firstIndex(where: { $0.id == fromPaneId })
            ?? validPanes.firstIndex(where: { $0.id == focusedPaneId })
            ?? 0
        guard let nextIdx = OrbitTerminalSplitLayoutLogic.nextPaneIndex(
            paneCount: validPanes.count,
            currentIndex: currentIdx,
            orientation: splitOrientation,
            direction: direction,
            preferredTopIndex: lastFocusedTopPaneIndex
        ) else {
            return
        }
        let targetPane = validPanes[nextIdx]
        guard let targetTab = hostTabs.first(where: { $0.id == targetPane.tabId }) else { return }
        markPaneFocused(pane: targetPane, paneIndex: nextIdx, tab: targetTab, focusResponder: true)
    }

    private func beginRenamingTab(_ shellTab: OrbitMacTerminalTabItem) {
        selectTab(shellTab)
        renamingTabId = shellTab.id
        renameDraftTitle = shellTab.title
        DispatchQueue.main.async {
            renameFieldFocused = true
        }
    }

    private func commitTabRename(tabId: String, hostId: String) {
        guard renamingTabId == tabId else { return }
        let trimmed = renameDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingTabId = nil
        renameDraftTitle = ""
        guard !trimmed.isEmpty,
              var tabs = store.ui.terminalTabsByHost[hostId],
              let idx = tabs.firstIndex(where: { $0.id == tabId }) else {
            requestFocusForActiveSurface(hostId: hostId)
            return
        }
        if tabs[idx].title != trimmed {
            tabs[idx].title = trimmed
            customRenamedTabIds.insert(tabId)
            store.ui.terminalTabsByHost[hostId] = tabs
            OrbitTerminalSurfaceRegistry.shared.updateDetachedWindowTitle(
                hostId: hostId,
                terminalId: tabs[idx].terminalId,
                title: "Orbit Terminal — \(trimmed)"
            )
        }
        requestFocusForActiveSurface(hostId: hostId)
    }

    private func cancelTabRename() {
        renamingTabId = nil
        renameDraftTitle = ""
        requestFocusForActiveSurface(hostId: effectiveHostId)
    }

    private func syncTabDetachedFlag(hostId: String, terminalId: String, isDetached: Bool) {
        guard var tabs = store.ui.terminalTabsByHost[hostId],
              let idx = tabs.firstIndex(where: { $0.terminalId == terminalId }),
              tabs[idx].isDetached != isDetached else {
            return
        }
        tabs[idx].isDetached = isDetached
        store.ui.terminalTabsByHost[hostId] = tabs
    }

    private func reconcileDetachedFlags(hostId: String) {
        guard var tabs = store.ui.terminalTabsByHost[hostId], !tabs.isEmpty else { return }
        var changed = false
        for idx in tabs.indices {
            let liveDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(
                hostId: hostId,
                terminalId: tabs[idx].terminalId
            )
            if tabs[idx].isDetached != liveDetached {
                tabs[idx].isDetached = liveDetached
                changed = true
            }
        }
        if changed {
            store.ui.terminalTabsByHost[hostId] = tabs
        }
    }

    private func syncDetachedSurfacesTheme(palette: OrbitPalette, fontSize: CGFloat, hostId: String) {
        for shellTab in hostTabs {
            if OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId) {
                OrbitTerminalSurfaceRegistry.shared
                    .existingSurface(hostId: hostId, terminalId: shellTab.terminalId)?
                    .applyTheme(palette: palette, fontSize: fontSize)
            }
        }
    }

    private func resolvedFocusedTab() -> OrbitMacTerminalTabItem? {
        if let focusedPaneId,
           let entry = splitPanes.first(where: { $0.id == focusedPaneId }),
           let matched = hostTabs.first(where: { $0.id == entry.tabId }) {
            return matched
        }
        return activeTab
    }

    private func nextAvailableSlot(in tabs: [OrbitMacTerminalTabItem]) -> UInt8? {
        let used = Set(tabs.map(\.slot))
        for candidate in UInt8(1)...UInt8(Self.maxSlots) {
            if !used.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    private func bootstrapTabsIfNeeded(hostId: String) async {
        guard !hostId.isEmpty else { return }
        reconcileDetachedFlags(hostId: hostId)
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []

        if let requestedId = terminalId, !requestedId.isEmpty {
            if let existing = tabs.first(where: { $0.terminalId == requestedId }) {
                selectTab(existing)
                return
            }
            let slot = nextAvailableSlot(in: tabs) ?? 1
            let title = store.fleet.hostDetailsById[hostId]?.terminals
                .first(where: { $0.terminalId == requestedId })?.title
            let cleanTitle = (title?.isEmpty == false ? title : nil) ?? "Shell \(slot)"
            let created = OrbitMacTerminalTabItem(
                hostId: hostId,
                terminalId: requestedId,
                slot: slot,
                title: cleanTitle,
                cwd: effectiveCwd,
                isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: requestedId)
            )
            tabs.append(created)
            store.ui.terminalTabsByHost[hostId] = tabs
            selectTab(created)
            return
        }

        if tabs.isEmpty {
            await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
            return
        }

        if let targetCwd = scopeContext.validCwd, !targetCwd.isEmpty {
            if let current = activeTab,
               tabs.contains(where: { $0.id == current.id }),
               OrbitPathLogic.areCanonicalPathsEqual(current.cwd, targetCwd) {
                requestFocusForActiveSurface(hostId: hostId)
                return
            }
            if let matchingMounted = tabs.first(where: { OrbitPathLogic.areCanonicalPathsEqual($0.cwd, targetCwd) }) {
                selectTab(matchingMounted)
                return
            }
            let mountedIds = Set(tabs.map(\.terminalId))
            if tabs.count < Self.maxSlots,
               let matchingDaemon = store.fleet.hostDetailsById[hostId]?.terminals.first(where: {
                   !mountedIds.contains($0.terminalId) && OrbitPathLogic.areCanonicalPathsEqual($0.cwd, targetCwd)
               }) {
                attachExistingTerminal(hostId: hostId, summary: matchingDaemon)
                return
            }
            if tabs.count < Self.maxSlots {
                await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                return
            }
        }

        if activeTabId == nil || !tabs.contains(where: { $0.id == activeTabId }) {
            if let first = tabs.first {
                selectTab(first)
            }
        } else {
            requestFocusForActiveSurface(hostId: hostId)
        }
    }

    private func spawnNewSlotTab(hostId: String, addAsSplit: Bool) async {
        guard !hostId.isEmpty, !isStartingSlot else { return }
        let existingTabs = store.ui.terminalTabsByHost[hostId] ?? []
        guard let slot = nextAvailableSlot(in: existingTabs) else {
            store.showToast(OrbitL10n.tr("All 8 terminal slots are currently in use"), style: .warning)
            return
        }
        isStartingSlot = true
        defer { isStartingSlot = false }

        let cwd = effectiveCwd
        let ensuredId = await store.ensureTerminalForSlot(hostId: hostId, cwd: cwd, slot: slot)
        let resolvedTermId = (ensuredId?.isEmpty == false ? ensuredId : nil) ?? "slot-\(slot)"
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []
        if let already = tabs.first(where: { $0.terminalId == resolvedTermId || $0.slot == slot }) {
            selectTab(already, addAsSplit: addAsSplit)
            await reconcilePlaceholdersAndMigrateSurfaces(hostId: hostId)
            return
        }
        let item = OrbitMacTerminalTabItem(
            hostId: hostId,
            terminalId: resolvedTermId,
            slot: slot,
            title: "Shell \(slot)",
            cwd: cwd,
            isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: resolvedTermId)
        )
        tabs.append(item)
        store.ui.terminalTabsByHost[hostId] = tabs
        store.ui.activeTerminalIdByHost[hostId] = resolvedTermId
        selectTab(item, addAsSplit: addAsSplit)
        await reconcilePlaceholdersAndMigrateSurfaces(hostId: hostId)
    }

    private func attachExistingTerminal(hostId: String, summary: FfiTerminalSummary) {
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []
        if let existing = tabs.first(where: { $0.terminalId == summary.terminalId }) {
            selectTab(existing)
            return
        }
        guard let slot = nextAvailableSlot(in: tabs) else {
            store.showToast(OrbitL10n.tr("All 8 terminal slots are currently in use"), style: .warning)
            return
        }
        let cleanTitle = summary.title.isEmpty ? "Shell \(slot)" : summary.title
        let item = OrbitMacTerminalTabItem(
            hostId: hostId,
            terminalId: summary.terminalId,
            slot: slot,
            title: cleanTitle,
            cwd: summary.cwd,
            isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: summary.terminalId)
        )
        tabs.append(item)
        store.ui.terminalTabsByHost[hostId] = tabs
        selectTab(item)

        if let core = store.session?.core {
            let termId = summary.terminalId
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.attachTerminal(hostId: hostId, terminalId: termId, slot: slot)
                }
            }
        }
    }

    private func selectTab(_ shellTab: OrbitMacTerminalTabItem, addAsSplit: Bool = false) {
        activeTabId = shellTab.id
        store.ui.activeTerminalIdByHost[shellTab.hostId] = shellTab.terminalId
        if addAsSplit && splitPanes.count < Self.maxSplitPanes {
            if splitPanes.isEmpty, let previous = hostTabs.first(where: { $0.id != shellTab.id }) {
                splitPanes.append(OrbitTerminalPaneEntry(id: "pane-\(previous.id)", tabId: previous.id))
            }
            let newPane = OrbitTerminalPaneEntry(id: "pane-\(shellTab.id)-\(UUID().uuidString.prefix(4))", tabId: shellTab.id)
            splitPanes.append(newPane)
            focusedPaneId = newPane.id
        } else if let existingPane = splitPanes.first(where: { $0.tabId == shellTab.id }) {
            focusedPaneId = existingPane.id
        } else if splitPanes.count <= 1 {
            let single = OrbitTerminalPaneEntry(id: "pane-\(shellTab.id)", tabId: shellTab.id)
            splitPanes = [single]
            focusedPaneId = single.id
        } else if let focusedId = focusedPaneId,
                  let idx = splitPanes.firstIndex(where: { $0.id == focusedId }) {
            splitPanes[idx].tabId = shellTab.id
        } else {
            splitPanes[0].tabId = shellTab.id
            focusedPaneId = splitPanes[0].id
        }
        terminalFocusNonce &+= 1
        OrbitTerminalSurfaceRegistry.shared
            .existingSurface(hostId: shellTab.hostId, terminalId: shellTab.terminalId)?
            .focusTerminal()
    }

    private func closeSplitPane(_ paneId: String) {
        splitPanes.removeAll { $0.id == paneId }
        if focusedPaneId == paneId {
            focusedPaneId = splitPanes.first?.id
            if let firstTabId = splitPanes.first?.tabId {
                activeTabId = firstTabId
            }
        }
        requestFocusForActiveSurface(hostId: effectiveHostId)
    }

    private func detachTabOnly(_ shellTab: OrbitMacTerminalTabItem) {
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: shellTab.hostId, terminalId: shellTab.terminalId)
        removeTabFromLists(shellTab)
        store.showToast(OrbitL10n.fmt("Detached %@ (still running in shim)", shellTab.title), style: .info)
    }

    private func killAndRemoveTab(_ shellTab: OrbitMacTerminalTabItem) async {
        // Reconcile any placeholder `"slot-N"` right before killing so `killTerminalSession` kills the real daemon PTY!
        await reconcilePlaceholdersAndMigrateSurfaces(hostId: shellTab.hostId)
        let latestTab = (store.ui.terminalTabsByHost[shellTab.hostId] ?? [])
            .first(where: { $0.id == shellTab.id }) ?? shellTab
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: latestTab.hostId, terminalId: latestTab.terminalId)
        await store.killTerminalSession(hostId: latestTab.hostId, terminalId: latestTab.terminalId)
        removeTabFromLists(latestTab)
    }

    private func removeTabFromLists(_ shellTab: OrbitMacTerminalTabItem) {
        if renamingTabId == shellTab.id {
            cancelTabRename()
        }
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: shellTab.hostId, terminalId: shellTab.terminalId)
        mountedSurfacesByKey.removeValue(forKey: surfaceKey)
        var tabs = store.ui.terminalTabsByHost[shellTab.hostId] ?? []
        tabs.removeAll { $0.id == shellTab.id }
        store.ui.terminalTabsByHost[shellTab.hostId] = tabs
        splitPanes.removeAll { $0.tabId == shellTab.id }
        if activeTabId == shellTab.id {
            activeTabId = tabs.first?.id
            if let nextTermId = tabs.first?.terminalId {
                store.ui.activeTerminalIdByHost[shellTab.hostId] = nextTermId
            } else {
                store.ui.activeTerminalIdByHost.removeValue(forKey: shellTab.hostId)
            }
        }
        if splitPanes.isEmpty, let next = tabs.first {
            let pane = OrbitTerminalPaneEntry(id: "pane-\(next.id)", tabId: next.id)
            splitPanes = [pane]
            focusedPaneId = pane.id
        }
        requestFocusForActiveSurface(hostId: shellTab.hostId)
    }

    private func dockBackWindow(hostId: String, terminalId: String) {
        OrbitTerminalSurfaceRegistry.shared.dockBackFromFloatingWindow(hostId: hostId, terminalId: terminalId)
        syncTabDetachedFlag(hostId: hostId, terminalId: terminalId, isDetached: false)
        detachedRefreshNonce &+= 1
        requestFocusForActiveSurface(hostId: hostId)
    }

    private func toggleDetachWindow(hostId: String, tab shellTab: OrbitMacTerminalTabItem, palette: OrbitPalette) {
        let isDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId)
        if isDetached {
            dockBackWindow(hostId: hostId, terminalId: shellTab.terminalId)
        } else {
            let storeRef = store
            let tabStableId = shellTab.id
            OrbitTerminalSurfaceRegistry.shared.detachToFloatingWindow(
                hostId: hostId,
                terminalId: shellTab.terminalId,
                title: "Orbit Terminal — \(shellTab.title)",
                slotFallback: shellTab.slot,
                desktop: store.desktopBridge,
                isDark: palette.isDark,
                fontSize: effectiveFontSize,
                palette: palette,
                preferredSize: preferences.detachedTerminalSize,
                onSizeChanged: { nextSize in
                    preferences.detachedTerminalSize = nextSize
                },
                onReattachRequested: {
                    if var tabs = storeRef.ui.terminalTabsByHost[hostId],
                       let idx = tabs.firstIndex(where: { $0.id == tabStableId }),
                       tabs[idx].isDetached {
                        tabs[idx].isDetached = false
                        storeRef.ui.terminalTabsByHost[hostId] = tabs
                    }
                    detachedRefreshNonce &+= 1
                }
            )
            syncTabDetachedFlag(hostId: hostId, terminalId: shellTab.terminalId, isDetached: true)
            detachedRefreshNonce &+= 1
        }
    }

    private func toggleSearch() {
        isSearchOpen.toggle()
        if isSearchOpen {
            DispatchQueue.main.async {
                searchFieldFocused = true
            }
        } else if let focusedTab = resolvedFocusedTab() {
            closeSearchAndRefocusTerminal(hostId: effectiveHostId, tab: focusedTab)
        }
    }

    private func adjustZoom(by delta: CGFloat) {
        fontSizeDelta = min(max(fontSizeDelta + delta, -4.0), 10.0)
    }

    private func appendSnippetToComposer(_ snippet: String) {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        orbitAppendInspectorTextToComposer("```\n\(trimmed)\n```", store: store)
        store.showToast(OrbitL10n.tr("Sent terminal output to Composer"), style: .success)
    }
}

private struct OrbitTerminalTabTitleLabel: View {
    let hostId: String
    let shellTab: OrbitMacTerminalTabItem
    let isCustomRenamed: Bool
    let isSelected: Bool
    let palette: OrbitPalette

    private var resolvedTitle: String {
        let defaultTitle = "Shell \(shellTab.slot)"
        if !isCustomRenamed && shellTab.title == defaultTitle,
           let surface = OrbitTerminalSurfaceRegistry.shared.existingSurface(
               hostId: hostId,
               terminalId: shellTab.terminalId
           ) {
            let liveTitle = surface.surfaceState.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !liveTitle.isEmpty {
                return liveTitle
            }
        }
        return shellTab.title
    }

    var body: some View {
        Text(resolvedTitle)
            .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .monospaced))
            .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 136)
    }
}

// MARK: - Isolated OSC 133 Command Blocks & Stream Disconnect Strip

private struct OrbitTerminalSurfaceStatusStrip: View {
    let surface: OrbitTerminalHostNSView
    let palette: OrbitPalette
    let onSendToComposer: (String) -> Void
    let onRerunCommand: (String) -> Void

    var body: some View {
        let state = surface.surfaceState
        VStack(spacing: 0) {
            if case let .disconnected(reason) = state.streamStatus {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.warning)
                    Text(reason ?? OrbitL10n.tr("Terminal stream disconnected"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button(OrbitL10n.tr("Reconnect")) {
                        surface.reconnectStream()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.warning.opacity(0.10))
                OrbitMacHairline()
            }

            if !state.oscBlocks.isEmpty {
                let activeBlock = state.selectedOscBlockId.flatMap { id in
                    state.oscBlocks.first(where: { $0.id == id })
                } ?? state.oscBlocks.last
                if let block = activeBlock {
                    let activeIndex = (state.oscBlocks.firstIndex(where: { $0.id == block.id }) ?? 0) + 1
                    HStack(spacing: 6) {
                        oscExitBadge(for: block)

                        Text(block.commandLine.isEmpty ? OrbitL10n.tr("Command") : block.commandLine)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text("\(activeIndex)/\(state.oscBlocks.count)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)

                        Button {
                            surface.jumpToOscBlock(direction: .prev)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex <= 1)
                        .help(OrbitL10n.tr("Previous Command Block (⌘↑)"))

                        Button {
                            surface.jumpToOscBlock(direction: .next)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex >= state.oscBlocks.count)
                        .help(OrbitL10n.tr("Next Command Block (⌘↓)"))

                        if !block.commandLine.isEmpty {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(block.commandLine, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Copy Command"))
                        }

                        Button {
                            let output = surface.extractOutput(for: block)
                            let header = block.commandLine.isEmpty ? "" : "$ \(block.commandLine)\n"
                            onSendToComposer("\(header)\(output)")
                        } label: {
                            Image(systemName: "arrow.turn.up.left")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Send Output to Composer"))
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(palette.elevated)
                    OrbitMacHairline()
                }
            }
        }
    }

    @ViewBuilder
    private func oscExitBadge(for block: OrbitOsc133CommandBlock) -> some View {
        if let code = block.exitCode {
            let ok = code == 0
            HStack(spacing: 3) {
                Image(systemName: ok ? "checkmark" : "xmark")
                    .font(.system(size: 11, weight: .semibold))
                if !ok {
                    Text("\(code)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                }
            }
            .foregroundStyle(ok ? palette.direct : palette.danger)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background((ok ? palette.direct : palette.danger).opacity(0.14), in: Capsule())
        } else if block.finishedAtMs == nil {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6, height: 6)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
        }
    }
}
