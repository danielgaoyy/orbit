import AppKit
import Observation
import SwiftUI

// MARK: - MainWorkspaceWindowController: Responsive Split Layout, Buffered Live Resize & Unified Toolbar

extension MainWorkspaceWindowController {
    // MARK: - Toolbar Setup & Dynamic Ambient Update / Actions Items

    func configureToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: ToolbarID.toolbar)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        if #available(macOS 15.0, *) {
            toolbar.allowsDisplayModeCustomization = false
        }
        window.toolbar = toolbar
        syncDynamicToolbarItems()
    }

    func syncDynamicToolbarItems() {
        guard let toolbar = window?.toolbar else { return }

        // 1. Ensure trailing `···` Conversation Actions menu item is present at the trailing edge.
        if !toolbar.items.contains(where: { $0.itemIdentifier == ToolbarID.conversationActions }) {
            toolbar.insertItem(withItemIdentifier: ToolbarID.conversationActions, at: toolbar.items.count)
        }

        // 2. Show Ambient Update pill strictly when `availableUpdateVersion != nil`.
        let hasUpdate = store.updater.availableUpdateVersion != nil
        let existingUpdateIdx = toolbar.items.firstIndex { $0.itemIdentifier == ToolbarID.updateAvailable }
        if hasUpdate && existingUpdateIdx == nil {
            let insertIndex = toolbar.items.firstIndex { $0.itemIdentifier == ToolbarID.toggleOverview }
                ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: ToolbarID.updateAvailable, at: insertIndex)
        } else if !hasUpdate, let removeIndex = existingUpdateIdx {
            toolbar.removeItem(at: removeIndex)
        }
    }

    func observeUpdaterAvailability() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            _ = store.updater.availableUpdateVersion
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                self.syncDynamicToolbarItems()
                self.observeUpdaterAvailability()
            }
        }
    }

    private func installAvailableUpdate() async {
        guard let core = store.session?.core else {
            store.showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        let errors = await store.updater.installAvailableUpdateWithRemoteGate(
            core: core,
            hosts: store.fleet.hosts
        )
        if !errors.isEmpty {
            store.showToast(errors.joined(separator: " · "), style: .warning)
        }
    }

    // MARK: - Responsive Narrow-Window Sidebar & Inspector Auto-Collapse / Auto-Restore

    var isWindowInLiveResize: Bool {
        (window?.inLiveResize == true) || splitViewController.splitView.inLiveResize
    }

    private func setSidebarItemCollapsed(_ collapsed: Bool, animated: Bool) {
        let shouldAnimate = animated
            && !isWindowInLiveResize
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            sidebarSplitItem.animator().isCollapsed = collapsed
        } else {
            sidebarSplitItem.isCollapsed = collapsed
        }
    }

    func updateResponsiveSidebarCollapseIfNeeded() {
        guard !isUpdatingResponsiveSidebar, let width = window?.frame.width else { return }
        isUpdatingResponsiveSidebar = true
        defer { isUpdatingResponsiveSidebar = false }
        let animateSidebar = !isWindowInLiveResize

        if width < Self.sidebarAutoCollapseWidth {
            if !sidebarSplitItem.isCollapsed {
                sidebarAutoCollapsedForNarrowWidth = true
                setSidebarItemCollapsed(true, animated: animateSidebar)
            }
            if !inspectorSplitItem.isCollapsed && !inspectorAutoCollapsedForNarrowWidth {
                inspectorAutoCollapsedForNarrowWidth = true
                applyInspectorCollapsed(true, animated: false, persistModelState: false)
            }
        } else if width >= Self.sidebarAutoRestoreWidth {
            if inspectorAutoCollapsedForNarrowWidth && inspectorSplitItem.isCollapsed {
                inspectorAutoCollapsedForNarrowWidth = false
                if store.sidePanel.isActiveScopeOpen {
                    applyInspectorCollapsed(false, animated: false, persistModelState: false)
                }
            }
            if sidebarAutoCollapsedForNarrowWidth && sidebarSplitItem.isCollapsed {
                let inspectorWidth = inspectorSplitItem.isCollapsed ? 0 : inspectorHostController.view.frame.width
                let canRestoreSidebar = (width - inspectorWidth - Self.minSidebarWidth) >= Self.minStageWidth
                if canRestoreSidebar {
                    sidebarAutoCollapsedForNarrowWidth = false
                    setSidebarItemCollapsed(false, animated: animateSidebar)
                }
            }
        }
    }

    func flushBufferedInspectorWidthIfNeeded(persistImmediately: Bool) {
        guard let buffered = pendingLiveResizeInspectorWidth else { return }
        pendingLiveResizeInspectorWidth = nil
        let stored = store.sidePanel.panelWidth
        if abs(buffered.width - stored) >= 2 {
            store.sidePanel.setWidth(
                buffered.width,
                viewportWidth: buffered.viewportWidth,
                persistImmediately: persistImmediately
            )
        }
    }

    func handleSplitViewDidResizeSubviews() {
        guard isObservingWindowState,
              !isSyncingInspectorCollapse,
              !isInspectorCollapseAnimating,
              !isApplyingStoredInspectorWidth,
              !isUpdatingResponsiveSidebar,
              !inspectorSplitItem.isCollapsed else {
            return
        }
        let splitView = splitViewController.splitView
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3,
              !splitView.isSubviewCollapsed(panes[2]) else {
            return
        }
        let currentWidth = panes[2].frame.width
        guard currentWidth >= CGFloat(OrbitSidePanelScopeModel.minWidth) - 1 else { return }
        let combinedWidth = panes[1].frame.width + currentWidth
        let viewportWidth = Double(max(combinedWidth, currentWidth + Self.minStageWidth))

        // During 120Hz live divider/window dragging (`inLiveResize` or modal `.eventTracking`),
        // buffer the width locally and flush once in `.default` RunLoop mode as soon as the drag ends.
        let isTrackingDrag = isWindowInLiveResize || RunLoop.main.currentMode == .eventTracking
        if isTrackingDrag {
            pendingLiveResizeInspectorWidth = (width: Double(currentWidth), viewportWidth: viewportWidth)
            if !hasPendingDefaultModeWidthFlush {
                hasPendingDefaultModeWidthFlush = true
                RunLoop.main.perform(inModes: [.default]) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.hasPendingDefaultModeWidthFlush = false
                        self.flushBufferedInspectorWidthIfNeeded(persistImmediately: true)
                    }
                }
            }
            return
        }

        let stored = CGFloat(store.sidePanel.panelWidth)
        if abs(currentWidth - stored) >= 2 {
            store.sidePanel.setWidth(
                Double(currentWidth),
                viewportWidth: viewportWidth,
                persistImmediately: false
            )
        }
    }

    func computeTargetInspectorWidth() -> CGFloat? {
        flushBufferedInspectorWidthIfNeeded(persistImmediately: false)
        let splitView = splitViewController.splitView
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3, splitView.bounds.width > 0 else { return nil }
        let sidebarWidth: CGFloat = sidebarSplitItem.isCollapsed ? 0 : panes[0].frame.width
        let dividerBudget = splitView.dividerThickness * (sidebarSplitItem.isCollapsed ? 1 : 2)
        let available = max(0, splitView.bounds.width - sidebarWidth - dividerBudget)
        guard available > CGFloat(OrbitSidePanelScopeModel.minWidth) else { return nil }
        let maxAllowed = max(CGFloat(OrbitSidePanelScopeModel.minWidth), available - Self.minStageWidth)
        let clamped = CGFloat(
            OrbitSidePanelScopeModel.clampWidth(
                store.sidePanel.panelWidth,
                viewportWidth: Double(available)
            )
        )
        return min(clamped, maxAllowed)
    }

    /// Pre-sizes the collapsed Inspector pane to the stored target width BEFORE AppKit starts its
    /// uncollapse animation so Divider 1 slides smoothly straight to `targetWidth` with zero post-animation snap!
    private func preApplyStoredInspectorWidthBeforeExpand() {
        let splitView = splitViewController.splitView
        splitView.layoutSubtreeIfNeeded()
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3, let targetWidth = computeTargetInspectorWidth() else { return }
        let targetHeight = max(1, splitView.bounds.height)
        isApplyingStoredInspectorWidth = true
        defer { isApplyingStoredInspectorWidth = false }
        if abs(panes[2].frame.width - targetWidth) >= 1 {
            panes[2].setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
        if abs(inspectorHostController.view.frame.width - targetWidth) >= 1 {
            inspectorHostController.view.setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
    }

    func applyStoredInspectorWidth(animated: Bool) {
        let splitView = splitViewController.splitView
        splitView.layoutSubtreeIfNeeded()
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3,
              !inspectorSplitItem.isCollapsed,
              let targetWidth = computeTargetInspectorWidth() else {
            return
        }
        if abs(panes[2].frame.width - targetWidth) < 2 {
            return
        }
        let sidebarWidth: CGFloat = sidebarSplitItem.isCollapsed ? 0 : panes[0].frame.width
        let targetDividerX = max(
            sidebarWidth + Self.minStageWidth,
            splitView.bounds.width - targetWidth - splitView.dividerThickness
        )
        isApplyingStoredInspectorWidth = true
        defer { isApplyingStoredInspectorWidth = false }
        setSplitDividerPosition(targetDividerX, ofDividerAt: 1, animated: animated, duration: 0.18)
    }

    private func yieldLeadingSidebarForInspectorIfNeeded(animated: Bool = true) {
        guard !sidebarSplitItem.isCollapsed else { return }
        let splitView = splitViewController.splitView
        let totalWidth = splitView.bounds.width
        guard totalWidth > 0 else { return }
        let sidebarWidth = max(Self.minSidebarWidth, currentSidebarWidth)
        let desiredInspector = CGFloat(OrbitSidePanelScopeModel.clampWidth(store.sidePanel.panelWidth))
        let remainingStage = totalWidth - sidebarWidth - min(desiredInspector, CGFloat(OrbitSidePanelScopeModel.defaultWidth))
        if remainingStage < Self.minStageWidth {
            sidebarAutoCollapsedForNarrowWidth = true
            isUpdatingResponsiveSidebar = true
            setSidebarItemCollapsed(true, animated: animated)
            isUpdatingResponsiveSidebar = false
        }
    }

    // MARK: - Public Window Actions

    func toggleSidebar() {
        sidebarAutoCollapsedForNarrowWidth = false
        splitViewController.toggleSidebar(nil)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        sidebarAutoCollapsedForNarrowWidth = false
        splitViewController.toggleSidebar(sender)
    }

    func toggleSidebarFilter() {
        if sidebarSplitItem.isCollapsed {
            sidebarAutoCollapsedForNarrowWidth = false
            splitViewController.toggleSidebar(nil)
        }
        if store.ui.isSidebarFilterOpen && !store.ui.sidebarFilterQuery.isEmpty {
            store.ui.sidebarFilterFocusNonce &+= 1
        } else {
            store.ui.isSidebarFilterOpen = true
            store.ui.sidebarFilterFocusNonce &+= 1
        }
    }

    func startNewSession(hostId: String? = nil, cwd: String? = nil) {
        store.startNewSessionDraft(hostId: hostId, cwd: cwd)
        focusComposer()
    }

    func toggleOverviewPanel() {
        store.toggleOverviewPanel(preferences: preferences)
    }

    func toggleInspector() {
        if let scope = store.activeInspectorScope {
            let isVisuallyCollapsed = inspectorSplitItem.isCollapsed
            inspectorAutoCollapsedForNarrowWidth = false
            if isVisuallyCollapsed {
                if store.sidePanel.tabs.isEmpty {
                    store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = true
                }
                if !store.sidePanel.isOpen {
                    store.sidePanel.setOpen(true, in: scope)
                }
                setInspectorCollapsed(false)
            } else {
                store.sidePanel.setOpen(false, in: scope)
                setInspectorCollapsed(true)
            }
        } else {
            setInspectorCollapsed(!inspectorSplitItem.isCollapsed)
        }
    }

    func focusComposer() {
        setWindowInspectorFocused(false)
        stageController.focusComposer()
    }

    func isResponderInsideInspector(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        return view === inspectorHostController.view || view.isDescendant(of: inspectorHostController.view)
    }

    func performStageFind() {
        stageController.performFindBarAction()
    }

    func performStageFindNext() {
        stageController.performFindNextAction()
    }

    func performStageFindPrevious() {
        stageController.performFindPreviousAction()
    }

    func focusSidebarSearch() {
        onOpenCommandPalette()
    }

    func setInspectorCollapsed(_ collapsed: Bool) {
        inspectorAutoCollapsedForNarrowWidth = false
        if let scope = store.activeInspectorScope, store.sidePanel.isOpen == collapsed {
            isSyncingInspectorCollapse = true
            store.sidePanel.setOpen(!collapsed, in: scope)
            isSyncingInspectorCollapse = false
        }
        applyInspectorCollapsed(collapsed, animated: true)
    }

    func applyInspectorCollapsed(_ collapsed: Bool, animated: Bool, persistModelState: Bool = true) {
        let wasHidden = !inspectorHostState.isVisible || inspectorSplitItem.isCollapsed
        let shouldAnimate = animated
            && !isWindowInLiveResize
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if collapsed {
            setWindowInspectorFocused(false)
        }

        if !collapsed {
            yieldLeadingSidebarForInspectorIfNeeded(animated: shouldAnimate)
            isInspectorCollapseAnimating = false
            if !inspectorHostState.isVisible {
                inspectorHostState.isVisible = true
            }
            if inspectorSplitItem.isCollapsed {
                preApplyStoredInspectorWidthBeforeExpand()
            }
        }
        if inspectorSplitItem.isCollapsed != collapsed {
            isSyncingInspectorCollapse = true
            if shouldAnimate {
                isInspectorCollapseAnimating = collapsed
                NSAnimationContext.runAnimationGroup({ context in
                    context.allowsImplicitAnimation = true
                    inspectorSplitItem.animator().isCollapsed = collapsed
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isObservingWindowState else { return }
                        self.isInspectorCollapseAnimating = false
                        if self.inspectorSplitItem.isCollapsed {
                            if self.inspectorHostState.isVisible {
                                self.inspectorHostState.isVisible = false
                            }
                            self.updateResponsiveSidebarCollapseIfNeeded()
                        }
                    }
                })
            } else {
                isInspectorCollapseAnimating = false
                inspectorSplitItem.isCollapsed = collapsed
                if collapsed {
                    if inspectorHostState.isVisible {
                        inspectorHostState.isVisible = false
                    }
                } else if wasHidden {
                    applyStoredInspectorWidth(animated: false)
                }
            }
            isSyncingInspectorCollapse = false
            if collapsed && !shouldAnimate {
                updateResponsiveSidebarCollapseIfNeeded()
            }
        } else {
            if inspectorHostState.isVisible == collapsed && !isInspectorCollapseAnimating {
                inspectorHostState.isVisible = !collapsed
            }
            if collapsed && sidebarAutoCollapsedForNarrowWidth && sidebarSplitItem.isCollapsed {
                updateResponsiveSidebarCollapseIfNeeded()
            }
        }
        if !collapsed && wasHidden && persistModelState {
            Task { @MainActor [weak self] in
                await self?.store.refreshActiveInspectorContent()
            }
        }
    }

    func handleInspectorSplitCollapsedChanged(_ collapsed: Bool) {
        guard isObservingWindowState, !isSyncingInspectorCollapse else { return }
        if collapsed {
            setWindowInspectorFocused(false)
        }
        if inspectorHostState.isVisible == collapsed {
            inspectorHostState.isVisible = !collapsed
        }
        if !inspectorAutoCollapsedForNarrowWidth,
           let scope = store.activeInspectorScope,
           store.sidePanel.isOpen == collapsed {
            isSyncingInspectorCollapse = true
            store.sidePanel.setOpen(!collapsed, in: scope)
            isSyncingInspectorCollapse = false
        }
        if collapsed {
            updateResponsiveSidebarCollapseIfNeeded()
        } else {
            applyStoredInspectorWidth(animated: false)
            Task { @MainActor [weak self] in
                await self?.store.refreshActiveInspectorContent()
            }
        }
    }

    func observeInspectorOpenState() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            _ = store.sidePanel.isActiveScopeOpen
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                let desiredCollapsed = !self.store.sidePanel.isActiveScopeOpen
                let shouldAnimate = !self.store.sidePanel.lastOpenTransitionWasScopeSwitch
                if !desiredCollapsed {
                    self.inspectorAutoCollapsedForNarrowWidth = false
                }
                self.applyInspectorCollapsed(desiredCollapsed, animated: shouldAnimate)
                self.observeInspectorOpenState()
            }
        }
    }

    func observeToolbarToggleBadges() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            _ = store.sidePanel.isActiveScopeOpen
            _ = store.sidePanel.unseenTabIDs
            _ = store.workspacePanel
            _ = store.activeScope
            _ = store.stageCanDockOverview
            _ = store.isOverviewPopoverOpen
            _ = store.cachedHiddenOverviewIndicatorTone
            _ = preferences.isOverviewPanelOpen
            _ = preferences.appearanceMode
            _ = preferences.systemAppearanceEpoch
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                self.refreshNativeToolbarToggleAppearance()
                self.observeToolbarToggleBadges()
            }
        }
    }

    func refreshNativeToolbarToggleAppearance() {
        let isDark = window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette = preferences.resolvedPalette(for: isDark ? .dark : .light)
        window?.backgroundColor = NSColor(palette.canvas)

        if let overviewItem = overviewToolbarItem {
            let isVisible = store.workspacePanel == .conversation
                && store.activeScope != nil
                && (store.stageCanDockOverview ? preferences.isOverviewPanelOpen : store.isOverviewPopoverOpen)
            let tone: OrbitOverviewIndicatorTone = isVisible ? .none : store.cachedHiddenOverviewIndicatorTone
            let dotNSColor: NSColor? = {
                switch tone {
                case .none: return nil
                case .approval: return NSColor(palette.warning)
                case .running: return NSColor(palette.direct)
                case .goal: return NSColor(palette.accentSky)
                }
            }()
            overviewItem.image = Self.makeNativeToolbarSymbolImage(
                systemName: "list.bullet",
                accessibilityDescription: OrbitL10n.tr("Overview"),
                dotColor: dotNSColor,
                activeTint: isVisible ? NSColor.labelColor : nil
            )
            switch tone {
            case .none:
                overviewItem.toolTip = OrbitL10n.tr("Toggle Overview (⌘⌥O)")
            case .approval:
                overviewItem.toolTip = "\(OrbitL10n.tr("Toggle Overview (⌘⌥O)")) — \(OrbitL10n.tr("Pending approval"))"
            case .running:
                overviewItem.toolTip = "\(OrbitL10n.tr("Toggle Overview (⌘⌥O)")) — \(OrbitL10n.tr("Active background work"))"
            case .goal:
                overviewItem.toolTip = "\(OrbitL10n.tr("Toggle Overview (⌘⌥O)")) — \(OrbitL10n.tr("Goal or timer active"))"
            }
        }

        if let inspectorItem = inspectorToolbarItem {
            let isOpen = store.sidePanel.isActiveScopeOpen
            let hasUnseen = !isOpen && !store.sidePanel.unseenTabIDs.isEmpty
            inspectorItem.image = Self.makeNativeToolbarSymbolImage(
                systemName: "sidebar.right",
                accessibilityDescription: OrbitL10n.tr("Inspector"),
                dotColor: hasUnseen ? NSColor(palette.accentSky) : nil,
                activeTint: isOpen ? NSColor.labelColor : nil
            )
            inspectorItem.toolTip = hasUnseen
                ? "\(OrbitL10n.tr("Toggle Inspector (⌘\\)")) — \(OrbitL10n.tr("Unseen updates"))"
                : OrbitL10n.tr("Toggle Inspector (⌘\\)")
        }
    }

    private static func makeNativeToolbarSymbolImage(
        systemName: String,
        accessibilityDescription: String,
        dotColor: NSColor?,
        activeTint: NSColor?
    ) -> NSImage? {
        guard let base = NSImage(systemSymbolName: systemName, accessibilityDescription: accessibilityDescription) else {
            return nil
        }
        guard let dotColor else {
            base.isTemplate = true
            return base
        }
        let canvasSize = NSSize(width: 22, height: 18)
        let composed = NSImage(size: canvasSize, flipped: false) { rect in
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            let styled = base.withSymbolConfiguration(symbolConfig) ?? base
            let drawTint = activeTint ?? NSColor.secondaryLabelColor
            let symbolSize = styled.size
            let drawRect = NSRect(
                x: floor((rect.width - symbolSize.width) * 0.5),
                y: floor((rect.height - symbolSize.height) * 0.5),
                width: symbolSize.width,
                height: symbolSize.height
            )
            if let tinted = styled.copy() as? NSImage {
                tinted.isTemplate = false
                tinted.lockFocus()
                drawTint.set()
                NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
                tinted.unlockFocus()
                tinted.draw(in: drawRect)
            } else {
                styled.draw(in: drawRect)
            }
            let dotRect = NSRect(x: rect.width - 6.5, y: rect.height - 6.5, width: 6, height: 6)
            dotColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        composed.isTemplate = false
        composed.accessibilityDescription = accessibilityDescription
        return composed
    }

    // MARK: - NSToolbarDelegate (Serene Native Unified Toolbar — macOS 26 Tahoe Liquid Glass)

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.defaultToolbarItemIdentifiers + [
            ToolbarID.updateAvailable,
            ToolbarID.conversationActions,
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.defaultToolbarItemIdentifiers
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.titleBreadcrumb:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let hosting = NSHostingView(
                rootView: OrbitMacToolbarBreadcrumbView(
                    store: store,
                    preferences: preferences,
                    sheetHostState: sheetHostState,
                    onRequestTitlebarZoom: { [weak self] in
                        self?.performTitlebarMaximizeToggle()
                    }
                )
            )
            hosting.sizingOptions = [.intrinsicContentSize]
            hosting.translatesAutoresizingMaskIntoConstraints = false
            hosting.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            NSLayoutConstraint.activate([
                hosting.heightAnchor.constraint(equalToConstant: 28),
                hosting.widthAnchor.constraint(
                    lessThanOrEqualToConstant: OrbitMacToolbarBreadcrumbView.maxPreferredWidth
                ),
            ])
            item.visibilityPriority = .high
            item.view = hosting
            return item

        case ToolbarID.commandPalette:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Search")
            item.toolTip = "\(OrbitL10n.tr("Search")) (\(store.shortcuts.effectiveChord(for: .commandPalette).macDisplayString))"
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: OrbitL10n.tr("Search"))
            item.target = self
            item.action = #selector(handleCommandPaletteToolbar(_:))
            return item

        case ToolbarID.updateAvailable:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Update")
            let hosting = NSHostingView(
                rootView: OrbitMacAmbientUpdateToolbarPill(
                    store: store,
                    preferences: preferences,
                    onInstall: { [weak self] in
                        Task { @MainActor [weak self] in
                            await self?.installAvailableUpdate()
                        }
                    }
                )
            )
            hosting.sizingOptions = [.intrinsicContentSize]
            hosting.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                hosting.heightAnchor.constraint(equalToConstant: 26),
            ])
            item.view = hosting
            return item

        case ToolbarID.toggleOverview:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Overview")
            item.toolTip = OrbitL10n.tr("Toggle Overview (⌘⌥O)")
            item.isBordered = true
            item.image = NSImage(
                systemSymbolName: "list.bullet",
                accessibilityDescription: OrbitL10n.tr("Overview")
            )
            item.target = self
            item.action = #selector(handleToggleOverviewToolbar(_:))
            overviewToolbarItem = item
            refreshNativeToolbarToggleAppearance()
            return item

        case ToolbarID.toggleInspector:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Inspector")
            item.toolTip = OrbitL10n.tr("Toggle Inspector (⌘\\)")
            item.isBordered = true
            item.image = NSImage(
                systemSymbolName: "sidebar.right",
                accessibilityDescription: OrbitL10n.tr("Inspector")
            )
            item.target = self
            item.action = #selector(handleToggleInspectorToolbar(_:))
            inspectorToolbarItem = item
            refreshNativeToolbarToggleAppearance()
            return item

        case ToolbarID.conversationActions:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Actions")
            item.toolTip = OrbitL10n.tr("Conversation Actions")
            item.image = NSImage(
                systemSymbolName: "ellipsis.circle",
                accessibilityDescription: OrbitL10n.tr("Conversation Actions")
            )
            item.showsIndicator = false
            item.menu = conversationActionsMenu
            return item

        default:
            return nil
        }
    }

    // MARK: - NSMenuDelegate (Trailing `···` Conversation Actions Menu with Remote Guards)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === conversationActionsMenu else { return }
        menu.removeAllItems()

        let hasConversation = store.workspacePanel == .conversation && store.activeScope != nil
        let isPinned = store.activeAgent?.isPinned ?? false
        let hasWorktreeOrGit = hasConversation
            && ((store.activeAgent?.worktreeBranch?.isEmpty == false) || store.activeRepoIsGit)
        let hasHosts = !store.fleet.hosts.isEmpty
        let hasCwd = !resolvedActiveCwdPath().isEmpty
        let isLocalHost = store.isActiveHostLocal

        func addActionItem(
            title: String,
            symbolName: String,
            action: Selector,
            enabled: Bool
        ) {
            let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
            menu.addItem(item)
        }

        addActionItem(
            title: OrbitL10n.tr("Rename Conversation"),
            symbolName: "pencil",
            action: #selector(handleToolbarRenameConversation(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: isPinned ? OrbitL10n.tr("Unpin Conversation") : OrbitL10n.tr("Pin Conversation"),
            symbolName: isPinned ? "pin.slash" : "pin",
            action: #selector(handleToolbarTogglePinConversation(_:)),
            enabled: hasConversation
        )
        menu.addItem(.separator())

        addActionItem(
            title: OrbitL10n.tr("Export Transcript…"),
            symbolName: "square.and.arrow.up",
            action: #selector(handleToolbarExportTranscript(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: OrbitL10n.tr("Copy Code Blocks…"),
            symbolName: "chevron.left.forwardslash.chevron.right",
            action: #selector(handleToolbarCopyCodeBlocks(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: OrbitL10n.tr("Worktree Handoff…"),
            symbolName: "arrow.triangle.branch",
            action: #selector(handleToolbarWorktreeHandoff(_:)),
            enabled: hasWorktreeOrGit
        )
        addActionItem(
            title: OrbitL10n.tr("Pair Mobile / QR Code…"),
            symbolName: "qrcode",
            action: #selector(handleToolbarPairingQr(_:)),
            enabled: hasHosts
        )
        menu.addItem(.separator())

        addActionItem(
            title: OrbitL10n.tr("Open in External Editor"),
            symbolName: "arrow.up.forward.app",
            action: #selector(handleToolbarOpenExternalEditor(_:)),
            enabled: hasCwd
        )
        if isLocalHost {
            addActionItem(
                title: OrbitL10n.tr("Reveal in Finder"),
                symbolName: "folder",
                action: #selector(handleToolbarRevealInFinder(_:)),
                enabled: hasCwd
            )
        }
        menu.addItem(.separator())

        addActionItem(
            title: OrbitL10n.tr("Fork Conversation"),
            symbolName: "tuningfork",
            action: #selector(handleToolbarForkConversation(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: OrbitL10n.tr("Archive Conversation"),
            symbolName: "archivebox",
            action: #selector(handleToolbarArchiveConversation(_:)),
            enabled: hasConversation
        )
    }

    private func resolvedActiveCwdPath() -> String {
        let trimmed = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if store.isActiveHostLocal && trimmed.hasPrefix("~") {
            return (trimmed as NSString).expandingTildeInPath
        }
        return trimmed
    }

    @objc private func handleCommandPaletteToolbar(_ sender: Any?) {
        onOpenCommandPalette()
    }

    @objc private func handleToggleOverviewToolbar(_ sender: Any?) {
        toggleOverviewPanel()
    }

    @objc private func handleToggleInspectorToolbar(_ sender: Any?) {
        toggleInspector()
    }

    @objc private func handleToolbarRenameConversation(_ sender: Any?) {
        guard store.activeScope != nil else { return }
        store.ui.isBreadcrumbRenameRequested = true
    }

    @objc private func handleToolbarTogglePinConversation(_ sender: Any?) {
        guard let scope = store.activeScope else { return }
        let isPinned = store.activeAgent?.isPinned ?? false
        store.setConversationPinned(hostId: scope.hostId, agentId: scope.agentId, pinned: !isPinned)
    }

    @objc private func handleToolbarExportTranscript(_ sender: Any?) {
        store.openExportTranscriptSheet()
    }

    @objc private func handleToolbarCopyCodeBlocks(_ sender: Any?) {
        store.openCopyCodeBlocksSheet()
    }

    @objc private func handleToolbarWorktreeHandoff(_ sender: Any?) {
        guard let scope = store.activeScope else { return }
        store.openWorktreeHandoffSheet(
            hostId: scope.hostId,
            agentId: scope.agentId,
            direction: nil
        )
    }

    @objc private func handleToolbarPairingQr(_ sender: Any?) {
        store.openPairingQrSheet()
    }

    @objc private func handleToolbarOpenExternalEditor(_ sender: Any?) {
        let rawCwd = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawCwd.isEmpty else { return }
        OrbitExternalEditorService.openWorkspaceOrFile(
            store: store,
            preferences: preferences,
            pathOrCwd: rawCwd
        )
    }

    @objc private func handleToolbarRevealInFinder(_ sender: Any?) {
        guard store.isActiveHostLocal else { return }
        let path = resolvedActiveCwdPath()
        guard !path.isEmpty else { return }
        _ = OrbitExternalEditorService.revealInFinder(path)
    }

    @objc private func handleToolbarForkConversation(_ sender: Any?) {
        guard store.activeScope != nil else { return }
        store.forkActiveSession(upToSeq: nil, worktree: false)
    }

    @objc private func handleToolbarArchiveConversation(_ sender: Any?) {
        guard let scope = store.activeScope else { return }
        store.archiveConversation(hostId: scope.hostId, agentId: scope.agentId)
    }

    // MARK: - NSWindowDelegate

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    func windowDidBecomeKey(_ notification: Notification) {
        claimActiveSheetHost()
        syncGlobalInspectorFocusFromThisKeyWindow()
    }

    func windowDidResize(_ notification: Notification) {
        updateResponsiveSidebarCollapseIfNeeded()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        flushBufferedInspectorWidthIfNeeded(persistImmediately: true)
        updateResponsiveSidebarCollapseIfNeeded()
    }

    func windowWillClose(_ notification: Notification) {
        flushBufferedInspectorWidthIfNeeded(persistImmediately: true)
        isObservingWindowState = false
        splitResizeObserver.invalidate()
        inspectorCollapsedObservation?.invalidate()
        inspectorCollapsedObservation = nil
        windowDoubleClickMonitor.invalidate()
        mediaLightboxController.dismiss()
        clearWindowInspectorFocusOnClose()
        inspectorHostState.isVisible = false
        sheetHostState.isActiveHost = false
        Self.liveControllers.remove(self)
        if Self.activeSheetHost === self {
            Self.activeSheetHost = nil
            let liveOthers = Self.liveControllers.allObjects.filter { $0 !== self }
            let visibleOthers = liveOthers.filter { $0.window?.isVisible == true }
            if let nextHost = visibleOthers.first(where: { $0.window?.isKeyWindow == true })
                ?? visibleOthers.first(where: { $0.window?.isMainWindow == true })
                ?? visibleOthers.first
                ?? liveOthers.first {
                nextHost.claimActiveSheetHost()
                nextHost.syncGlobalInspectorFocusFromThisKeyWindow()
            } else if store.workbench.isInspectorFocused {
                store.workbench.isInspectorFocused = false
            }
        }
        onWindowWillClose?()
    }
}
