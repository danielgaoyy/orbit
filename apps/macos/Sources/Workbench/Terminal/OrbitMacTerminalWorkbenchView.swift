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
    @State var customRenamedTabIds: Set<String> = []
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
                OrbitInspectorInlineConfirmBar(
                    message: OrbitL10n.fmt("Close \"%@\"? Detach keeps the shell running in its shim.", closingTab.title),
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

                        HStack(spacing: 6) {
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
                        .padding(.trailing, 6)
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
                    .padding(.horizontal, 8)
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
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Terminal Options"))
            }
        }
    }

    // MARK: - Attach Surviving Shims Popover (`<= 280pt`)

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
        .padding(12)
        .frame(width: 280)
        .background(palette.drawer)
    }

    // MARK: - In-Terminal Search Overlay Bar (320pt Narrow-Safe Regex Error Row)

    @ViewBuilder
    private func searchOverlayBar(palette: OrbitPalette, hostId: String, tab: OrbitMacTerminalTabItem) -> some View {
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: tab.terminalId)
        let surface = mountedSurfacesByKey[surfaceKey]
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
