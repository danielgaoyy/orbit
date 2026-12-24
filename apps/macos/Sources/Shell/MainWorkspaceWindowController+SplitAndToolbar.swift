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
        splitResizeObserver.observe(
            name: OrbitLocalizationState.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                self.refreshNativeToolbarToggleAppearance()
            }
        }
    }

    func syncDynamicToolbarItems() {
        guard let toolbar = window?.toolbar else { return }

        // 1. Ensure `···` Conversation Actions stays anchored inside the Stage segment
        //    (strictly before `workbenchTrackingSeparator`, never drifting above Inspector).
        if !toolbar.items.contains(where: { $0.itemIdentifier == ToolbarID.conversationActions }) {
            let insertIndex = toolbar.items.firstIndex { $0.itemIdentifier == ToolbarID.workbenchTrackingSeparator }
                ?? toolbar.items.firstIndex { $0.itemIdentifier == ToolbarID.toggleInspector }
                ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: ToolbarID.conversationActions, at: insertIndex)
        }

        // 2. Sync Right Inspector's unified 52pt Liquid Glass tab strip strictly after
        //    `workbenchTrackingSeparator` ONLY while Inspector is open (top-right keeps ONLY `◫`).
        let showInspectorHeaderItems = !inspectorSplitItem.isCollapsed && !isInspectorCollapseAnimating
        if showInspectorHeaderItems {
            if let sepIdx = toolbar.items.firstIndex(where: { $0.itemIdentifier == ToolbarID.workbenchTrackingSeparator }),
               !toolbar.items.contains(where: { $0.itemIdentifier == ToolbarID.inspectorTabStrip }) {
                toolbar.insertItem(withItemIdentifier: ToolbarID.inspectorTabStrip, at: sepIdx + 1)
            }
            updateInspectorTabStripMaxWidth()
        } else {
            for idx in stride(from: toolbar.items.count - 1, through: 0, by: -1) {
                if toolbar.items[idx].itemIdentifier == ToolbarID.inspectorTabStrip {
                    toolbar.removeItem(at: idx)
                }
            }
        }
    }

    func resolvedInspectorTabStripMaxWidth(explicitInspectorWidth: CGFloat? = nil) -> CGFloat {
        let liveWidth: CGFloat = {
            if let explicit = explicitInspectorWidth, explicit > 1 {
                return explicit
            }
            let panes = splitViewController.splitView.arrangedSubviews
            if !inspectorSplitItem.isCollapsed, panes.count >= 3, panes[2].frame.width >= CGFloat(OrbitSidePanelScopeModel.minWidth) - 1 {
                return panes[2].frame.width
            }
            return CGFloat(OrbitSidePanelScopeModel.clampWidth(store.sidePanel.panelWidth))
        }()
        // Reserve ~64pt inside the Inspector toolbar segment for `[◫]` + margins so the
        // Liquid Glass title/tab capsule expands cleanly across 320–1400pt without overflowing into `>>`.
        return max(160, floor(liveWidth - 64))
    }

    func updateInspectorTabStripMaxWidth(explicitInspectorWidth: CGFloat? = nil) {
        guard let constraint = inspectorTabStripMaxWidthConstraint else { return }
        let target = resolvedInspectorTabStripMaxWidth(explicitInspectorWidth: explicitInspectorWidth)
        if abs(constraint.constant - target) >= 1.0 {
            constraint.constant = target
        }
    }

    // MARK: - Responsive Narrow-Window Sidebar & Inspector Auto-Collapse / Auto-Restore

    var isWindowInLiveResize: Bool {
        (window?.inLiveResize == true) || splitViewController.splitView.inLiveResize
    }

    func predictedStageWidth(
        sidebarCollapsed: Bool,
        inspectorCollapsed: Bool,
        targetInspectorWidth: CGFloat? = nil
    ) -> CGFloat? {
        let splitView = splitViewController.splitView
        let totalWidth = splitView.bounds.width
        guard totalWidth > 0 else { return nil }
        let panes = splitView.arrangedSubviews
        let divider = splitView.dividerThickness
        let resolvedSidebarW: CGFloat = {
            let live = (!sidebarSplitItem.isCollapsed && panes.count >= 1) ? panes[0].frame.width : 0
            if live >= Self.minSidebarWidth - 1 {
                return live
            }
            if lastNonCollapsedSidebarWidth >= Self.minSidebarWidth - 1 {
                return lastNonCollapsedSidebarWidth
            }
            return Self.defaultSidebarWidth
        }()
        let resolvedInspectorW: CGFloat = {
            if let explicit = targetInspectorWidth {
                return explicit
            }
            if !inspectorSplitItem.isCollapsed,
               panes.count >= 3,
               panes[2].frame.width >= CGFloat(OrbitSidePanelScopeModel.minWidth) - 1 {
                return panes[2].frame.width
            }
            return computeTargetInspectorWidth(assumingSidebarCollapsed: sidebarCollapsed)
                ?? CGFloat(OrbitSidePanelScopeModel.defaultWidth)
        }()

        // Compute incrementally from live `panes[1].frame.width` when available so macOS 26/27
        // Tahoe floating Liquid Glass sidebar insets or divider margins cancel out to 0.0pt!
        if panes.count >= 3, panes[1].frame.width > 1 {
            let currentSidebarOccupied: CGFloat = sidebarSplitItem.isCollapsed
                ? 0
                : (panes[0].frame.width + divider)
            let targetSidebarOccupied: CGFloat = sidebarCollapsed
                ? 0
                : (resolvedSidebarW + divider)
            let currentInspectorOccupied: CGFloat = inspectorSplitItem.isCollapsed
                ? 0
                : (panes[2].frame.width + divider)
            let targetInspectorOccupied: CGFloat = inspectorCollapsed
                ? 0
                : (resolvedInspectorW + divider)
            let predicted = panes[1].frame.width
                + (currentSidebarOccupied - targetSidebarOccupied)
                + (currentInspectorOccupied - targetInspectorOccupied)
            return max(Self.minStageWidth, predicted)
        }

        let sidebarW: CGFloat = sidebarCollapsed ? 0 : resolvedSidebarW
        let inspectorW: CGFloat = inspectorCollapsed ? 0 : resolvedInspectorW
        let visibleDividers = (sidebarCollapsed ? 0 : 1) + (inspectorCollapsed ? 0 : 1)
        let dividerBudget = divider * CGFloat(visibleDividers)
        return max(Self.minStageWidth, totalWidth - sidebarW - inspectorW - dividerBudget)
    }

    private func setSidebarItemCollapsed(_ collapsed: Bool, animated: Bool) {
        guard sidebarSplitItem.isCollapsed != collapsed else { return }
        if collapsed, currentSidebarWidth >= Self.minSidebarWidth - 1 {
            lastNonCollapsedSidebarWidth = currentSidebarWidth
        }
        let shouldAnimate = animated
            && !isWindowInLiveResize
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            let duration: TimeInterval = 0.22
            let stageGen: UInt64? = predictedStageWidth(
                sidebarCollapsed: collapsed,
                inspectorCollapsed: inspectorSplitItem.isCollapsed
            ).map { targetStageWidth in
                stageController.beginSplitTransition(
                    targetStageWidth: targetStageWidth,
                    duration: duration
                )
            }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                sidebarSplitItem.animator().isCollapsed = collapsed
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isObservingWindowState else { return }
                    if let stageGen {
                        self.stageController.endSplitTransition(generation: stageGen)
                    }
                }
            })
        } else {
            stageController.endSplitTransition()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sidebarSplitItem.isCollapsed = collapsed
            splitViewController.splitView.layoutSubtreeIfNeeded()
            CATransaction.commit()
            _ = stageController.syncOverviewLayout(deferStoreMutations: false)
        }
    }

    func updateResponsiveSidebarCollapseIfNeeded(animated: Bool? = nil) {
        guard !isUpdatingResponsiveSidebar, let width = window?.frame.width else { return }
        isUpdatingResponsiveSidebar = true
        defer { isUpdatingResponsiveSidebar = false }
        let animateSidebar = (animated ?? true) && !isWindowInLiveResize

        if width < Self.sidebarAutoCollapseWidth {
            if !sidebarSplitItem.isCollapsed {
                sidebarAutoCollapsedForNarrowWidth = true
                setSidebarItemCollapsed(true, animated: animateSidebar)
            }
            if !inspectorSplitItem.isCollapsed && !inspectorAutoCollapsedForNarrowWidth {
                inspectorAutoCollapsedForNarrowWidth = true
                applyInspectorCollapsed(
                    true,
                    animated: false,
                    persistModelState: false,
                    allowSidebarAutoRestoreAnimation: animateSidebar
                )
            }
        } else if width >= Self.sidebarAutoRestoreWidth {
            if inspectorAutoCollapsedForNarrowWidth && inspectorSplitItem.isCollapsed {
                inspectorAutoCollapsedForNarrowWidth = false
                if store.workspacePanel == .conversation && store.sidePanel.isActiveScopeOpen {
                    applyInspectorCollapsed(
                        false,
                        animated: false,
                        persistModelState: false,
                        allowSidebarAutoRestoreAnimation: animateSidebar
                    )
                }
            }
            if sidebarAutoCollapsedForNarrowWidth && sidebarSplitItem.isCollapsed {
                let inspectorWidth = inspectorSplitItem.isCollapsed ? 0 : inspectorContainerController.view.frame.width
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
              !isInspectorTransitionAnimating,
              !isApplyingStoredInspectorWidth,
              !isUpdatingResponsiveSidebar else {
            return
        }
        let splitView = splitViewController.splitView
        let panes = splitView.arrangedSubviews
        if !sidebarSplitItem.isCollapsed,
           panes.count >= 1,
           panes[0].frame.width >= Self.minSidebarWidth - 1 {
            lastNonCollapsedSidebarWidth = panes[0].frame.width
        }

        // During 120Hz live divider/window dragging (`inLiveResize` or modal `.eventTracking`),
        // immediately cancel any programmatic split lock, activate coarse TextKit bucketing for
        // BOTH Sidebar and Inspector divider drags, and flush cleanly once dragging ends.
        let isTrackingDrag = isWindowInLiveResize || RunLoop.main.currentMode == .eventTracking
        if isTrackingDrag {
            if stageController.isSplitTransitionActive {
                stageController.endSplitTransition()
            }
            if inspectorContainerController.isWidthLockedForSlide {
                inspectorContainerController.unlockWidthAfterSlide()
            }
            OrbitMacResizePerformanceState.shared.isDraggingSplitDivider = true
            if !hasPendingDefaultModeWidthFlush {
                hasPendingDefaultModeWidthFlush = true
                RunLoop.main.perform(inModes: [.default]) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.hasPendingDefaultModeWidthFlush = false
                        OrbitMacResizePerformanceState.shared.isDraggingSplitDivider = false
                        self.flushBufferedInspectorWidthIfNeeded(persistImmediately: true)
                    }
                }
            }
        }

        guard !inspectorSplitItem.isCollapsed,
              panes.count >= 3,
              !splitView.isSubviewCollapsed(panes[2]) else {
            return
        }
        let currentWidth = panes[2].frame.width
        guard currentWidth >= CGFloat(OrbitSidePanelScopeModel.minWidth) - 1 else { return }
        updateInspectorTabStripMaxWidth(explicitInspectorWidth: currentWidth)
        let combinedWidth = panes[1].frame.width + currentWidth
        let viewportWidth = Double(max(combinedWidth, currentWidth + Self.minStageWidth))

        if isTrackingDrag {
            pendingLiveResizeInspectorWidth = (width: Double(currentWidth), viewportWidth: viewportWidth)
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

    func computeTargetInspectorWidth(assumingSidebarCollapsed: Bool? = nil) -> CGFloat? {
        flushBufferedInspectorWidthIfNeeded(persistImmediately: false)
        let splitView = splitViewController.splitView
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3, splitView.bounds.width > 0 else { return nil }
        let effectiveSidebarCollapsed = assumingSidebarCollapsed ?? sidebarSplitItem.isCollapsed
        let sidebarWidth: CGFloat = effectiveSidebarCollapsed ? 0 : panes[0].frame.width
        let dividerBudget = splitView.dividerThickness * (effectiveSidebarCollapsed ? 1 : 2)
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
    private func preApplyStoredInspectorWidthBeforeExpand(assumingSidebarCollapsed: Bool? = nil) {
        let splitView = splitViewController.splitView
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3,
              let targetWidth = computeTargetInspectorWidth(assumingSidebarCollapsed: assumingSidebarCollapsed) else {
            return
        }
        let targetHeight = max(1, splitView.bounds.height)
        let needsPaneResize = abs(panes[2].frame.width - targetWidth) >= 1
            || abs(panes[2].frame.height - targetHeight) >= 1
        let needsContainerResize = abs(inspectorContainerController.view.frame.width - targetWidth) >= 1
            || abs(inspectorContainerController.view.frame.height - targetHeight) >= 1
        guard needsPaneResize || needsContainerResize else { return }
        isApplyingStoredInspectorWidth = true
        defer { isApplyingStoredInspectorWidth = false }
        if needsPaneResize {
            panes[2].setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
        if needsContainerResize {
            inspectorContainerController.view.setFrameSize(NSSize(width: targetWidth, height: targetHeight))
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

    private func shouldYieldLeadingSidebarForInspector() -> Bool {
        guard !sidebarSplitItem.isCollapsed else { return false }
        let splitView = splitViewController.splitView
        let totalWidth = splitView.bounds.width
        guard totalWidth > 0 else { return false }
        let sidebarWidth = max(Self.minSidebarWidth, currentSidebarWidth)
        let desiredInspector = CGFloat(OrbitSidePanelScopeModel.clampWidth(store.sidePanel.panelWidth))
        let remainingStage = totalWidth - sidebarWidth - min(desiredInspector, CGFloat(OrbitSidePanelScopeModel.defaultWidth))
        return remainingStage < Self.minStageWidth
    }

    private func yieldLeadingSidebarForInspectorIfNeeded(animated: Bool = true) {
        guard shouldYieldLeadingSidebarForInspector() else { return }
        sidebarAutoCollapsedForNarrowWidth = true
        isUpdatingResponsiveSidebar = true
        setSidebarItemCollapsed(true, animated: animated)
        isUpdatingResponsiveSidebar = false
    }

    // MARK: - Public Window Actions

    func toggleSidebar() {
        sidebarAutoCollapsedForNarrowWidth = false
        setSidebarItemCollapsed(!sidebarSplitItem.isCollapsed, animated: true)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        sidebarAutoCollapsedForNarrowWidth = false
        setSidebarItemCollapsed(!sidebarSplitItem.isCollapsed, animated: true)
    }

    func toggleSidebarFilter() {
        if sidebarSplitItem.isCollapsed {
            sidebarAutoCollapsedForNarrowWidth = false
            setSidebarItemCollapsed(false, animated: true)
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
        guard store.workspacePanel == .conversation else { return }
        if let scope = store.activeInspectorScope {
            let isVisuallyCollapsed = inspectorSplitItem.isCollapsed
            inspectorAutoCollapsedForNarrowWidth = false
            if isVisuallyCollapsed && store.sidePanel.tabs.isEmpty {
                store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = true
            }
            setInspectorCollapsed(!isVisuallyCollapsed)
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

    /// Synchronously reconciles the Right Side Panel, any in-flight split transition, leading
    /// sidebar auto-yield restoration, toolbar tab strip, and Stage Overview width in the EXACT
    /// same RunLoop tick as `selectSession` / `startNewSessionDraft` / `openAutomations` /
    /// `openPersonalAgent` — eliminating 1-frame Inspector open/close flashes and double Stage reflows.
    func handleStageContextDidChange() {
        guard isObservingWindowState else { return }

        // Cancel any in-flight split transition, delayed teardown, or stale refresh from the
        // previous conversation so animations/tasks never bleed across a scope switch.
        if isInspectorTransitionAnimating
            || isInspectorCollapseAnimating
            || stageController.isSplitTransitionActive
            || inspectorContainerController.isWidthLockedForSlide {
            inspectorTransitionGeneration &+= 1
            isInspectorTransitionAnimating = false
            isInspectorCollapseAnimating = false
            stageController.endSplitTransition()
            inspectorContainerController.unlockWidthAfterSlide()
        }
        pendingInspectorTeardownTask?.cancel()
        pendingInspectorTeardownTask = nil
        pendingInspectorRefreshTask?.cancel()
        pendingInspectorRefreshTask = nil

        // Reset Inspector focus & split-pane slot cleanly on scope transition.
        setWindowInspectorFocused(false)
        if store.workbench.focusedInspectorSlot != 0 {
            store.workbench.focusedInspectorSlot = 0
        }

        let desiredOpen = (store.workspacePanel == .conversation) && store.sidePanel.isActiveScopeOpen
        if let width = window?.frame.width, width > 0, width < Self.sidebarAutoCollapseWidth {
            inspectorAutoCollapsedForNarrowWidth = desiredOpen
            applyInspectorCollapsed(
                true,
                animated: false,
                persistModelState: false,
                allowSidebarAutoRestoreAnimation: false
            )
            return
        }

        inspectorAutoCollapsedForNarrowWidth = false
        applyInspectorCollapsed(
            !desiredOpen,
            animated: false,
            persistModelState: false,
            allowSidebarAutoRestoreAnimation: false
        )
    }

    func applyInspectorCollapsed(
        _ collapsed: Bool,
        animated: Bool,
        persistModelState: Bool = true,
        allowSidebarAutoRestoreAnimation: Bool = true
    ) {
        let wasHidden = !inspectorHostState.isVisible || inspectorSplitItem.isCollapsed
        let shouldAnimate = animated
            && !isWindowInLiveResize
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if collapsed {
            pendingInspectorRefreshTask?.cancel()
            pendingInspectorRefreshTask = nil
            setWindowInspectorFocused(false)
        } else {
            pendingInspectorTeardownTask?.cancel()
            pendingInspectorTeardownTask = nil
            if inspectorContainerController.view.isHidden {
                inspectorContainerController.view.isHidden = false
            }
        }

        let shouldYieldSidebar = !collapsed && shouldYieldLeadingSidebarForInspector()
        let willSidebarBeCollapsed = shouldYieldSidebar || sidebarSplitItem.isCollapsed
        let futureInspectorWidth: CGFloat? = collapsed
            ? 0
            : computeTargetInspectorWidth(assumingSidebarCollapsed: willSidebarBeCollapsed)

        if !collapsed {
            if !shouldAnimate && shouldYieldSidebar {
                yieldLeadingSidebarForInspectorIfNeeded(animated: false)
            }
            isInspectorCollapseAnimating = false
            if shouldAnimate, inspectorSplitItem.isCollapsed, let targetW = futureInspectorWidth {
                // Lock Inspector's inner SwiftUI host to its final width BEFORE revealing it so
                // it builds once at full target width and slides in cleanly without 0→480pt squishing.
                inspectorContainerController.lockWidthForSlide(targetW)
            }
            if inspectorSplitItem.isCollapsed {
                preApplyStoredInspectorWidthBeforeExpand(assumingSidebarCollapsed: willSidebarBeCollapsed)
            }
            if !inspectorHostState.isVisible {
                inspectorHostState.isVisible = true
            }
        }
        if inspectorSplitItem.isCollapsed != collapsed {
            isSyncingInspectorCollapse = true
            if shouldAnimate {
                inspectorTransitionGeneration &+= 1
                let inspGen = inspectorTransitionGeneration
                let duration: TimeInterval = 0.22
                isInspectorTransitionAnimating = true
                isInspectorCollapseAnimating = collapsed
                if collapsed {
                    // Remove the Inspector toolbar tab capsule up-front so AppKit's Tahoe toolbar
                    // never mutates & re-layouts right on top of `endSplitTransition()`.
                    syncDynamicToolbarItems()
                    let panes = splitViewController.splitView.arrangedSubviews
                    let currentInspW = (panes.count >= 3 && panes[2].frame.width >= CGFloat(OrbitSidePanelScopeModel.minWidth) - 1)
                        ? panes[2].frame.width
                        : CGFloat(OrbitSidePanelScopeModel.clampWidth(store.sidePanel.panelWidth))
                    inspectorContainerController.lockWidthForSlide(currentInspW)
                }
                if shouldYieldSidebar, currentSidebarWidth >= Self.minSidebarWidth - 1 {
                    lastNonCollapsedSidebarWidth = currentSidebarWidth
                }
                let stageGen: UInt64? = predictedStageWidth(
                    sidebarCollapsed: willSidebarBeCollapsed,
                    inspectorCollapsed: collapsed,
                    targetInspectorWidth: collapsed ? 0 : futureInspectorWidth
                ).map { targetStageWidth in
                    stageController.beginSplitTransition(
                        targetStageWidth: targetStageWidth,
                        duration: duration
                    )
                }
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = duration
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    if shouldYieldSidebar {
                        // Coordinate sidebar yield & inspector expand inside ONE animation transaction
                        // without `allowsImplicitAnimation` so SwiftUI Markdown/TextKit sublayers never jitter.
                        sidebarAutoCollapsedForNarrowWidth = true
                        isUpdatingResponsiveSidebar = true
                        sidebarSplitItem.animator().isCollapsed = true
                        isUpdatingResponsiveSidebar = false
                    }
                    inspectorSplitItem.animator().isCollapsed = collapsed
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isObservingWindowState else { return }
                        if self.inspectorTransitionGeneration == inspGen {
                            self.isInspectorTransitionAnimating = false
                            self.isInspectorCollapseAnimating = false
                            self.inspectorContainerController.unlockWidthAfterSlide()
                            if self.inspectorSplitItem.isCollapsed {
                                // Settle Stage FIRST so the final animated frame never competes with
                                // synchronous offscreen SwiftUI workbench teardown.
                                if let stageGen {
                                    self.stageController.endSplitTransition(generation: stageGen)
                                }
                                self.inspectorContainerController.view.isHidden = true
                                self.syncDynamicToolbarItems()
                                self.refreshNativeToolbarToggleAppearance()
                                self.updateResponsiveSidebarCollapseIfNeeded()
                                self.scheduleDeferredOffscreenInspectorTeardown(generation: inspGen)
                                return
                            } else {
                                // Settle exact divider position BEFORE unlocking Stage so Stage
                                // unlocks straight onto its exact final width with 0pt post-settle jump!
                                self.applyStoredInspectorWidth(animated: false)
                                self.syncDynamicToolbarItems()
                                self.updateInspectorTabStripMaxWidth()
                                self.refreshNativeToolbarToggleAppearance()
                            }
                        }
                        if let stageGen {
                            self.stageController.endSplitTransition(generation: stageGen)
                        }
                    }
                })
            } else {
                inspectorTransitionGeneration &+= 1
                isInspectorTransitionAnimating = false
                isInspectorCollapseAnimating = false
                stageController.endSplitTransition()
                inspectorContainerController.unlockWidthAfterSlide()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                inspectorSplitItem.isCollapsed = collapsed
                if collapsed {
                    inspectorContainerController.view.isHidden = true
                    if inspectorHostState.isVisible {
                        inspectorHostState.isVisible = false
                    }
                } else {
                    applyStoredInspectorWidth(animated: false)
                }
                splitViewController.splitView.layoutSubtreeIfNeeded()
                CATransaction.commit()
                // Synchronously reconcile Stage's Overview column against the new Stage width
                // (prevents stale `overviewReserveWidth == 320` crushing Stage text when Inspector opens!).
                _ = stageController.syncOverviewLayout(deferStoreMutations: false)
                syncDynamicToolbarItems()
                if !collapsed {
                    updateInspectorTabStripMaxWidth()
                }
                refreshNativeToolbarToggleAppearance()
            }
            if !collapsed && shouldAnimate {
                syncDynamicToolbarItems()
                updateInspectorTabStripMaxWidth(explicitInspectorWidth: futureInspectorWidth)
            }
            isSyncingInspectorCollapse = false
            if collapsed && !shouldAnimate {
                updateResponsiveSidebarCollapseIfNeeded(animated: allowSidebarAutoRestoreAnimation)
            }
        } else {
            if !isInspectorTransitionAnimating && inspectorContainerController.isWidthLockedForSlide {
                inspectorContainerController.unlockWidthAfterSlide()
            }
            if !shouldAnimate && !collapsed {
                applyStoredInspectorWidth(animated: false)
                splitViewController.splitView.layoutSubtreeIfNeeded()
                _ = stageController.syncOverviewLayout(deferStoreMutations: false)
            }
            if collapsed && !inspectorContainerController.view.isHidden && !isInspectorTransitionAnimating {
                inspectorContainerController.view.isHidden = true
            }
            if inspectorHostState.isVisible == collapsed && !isInspectorCollapseAnimating {
                inspectorHostState.isVisible = !collapsed
            }
            if !shouldAnimate {
                syncDynamicToolbarItems()
                if !collapsed {
                    updateInspectorTabStripMaxWidth()
                }
                refreshNativeToolbarToggleAppearance()
            }
            if collapsed && sidebarAutoCollapsedForNarrowWidth && sidebarSplitItem.isCollapsed {
                updateResponsiveSidebarCollapseIfNeeded(animated: allowSidebarAutoRestoreAnimation)
            }
        }
        if !collapsed && wasHidden && persistModelState {
            pendingInspectorRefreshTask?.cancel()
            let refreshDelayNs: UInt64 = shouldAnimate ? 230_000_000 : 0
            pendingInspectorRefreshTask = Task { @MainActor [weak self] in
                if refreshDelayNs > 0 {
                    try? await Task.sleep(nanoseconds: refreshDelayNs)
                }
                guard !Task.isCancelled,
                      let self,
                      self.isObservingWindowState,
                      !self.inspectorSplitItem.isCollapsed else {
                    return
                }
                await self.store.refreshActiveInspectorContent()
            }
        }
    }

    func handleInspectorSplitCollapsedChanged(_ collapsed: Bool) {
        guard isObservingWindowState, !isSyncingInspectorCollapse else { return }
        pendingInspectorTeardownTask?.cancel()
        pendingInspectorTeardownTask = nil
        inspectorContainerController.view.isHidden = collapsed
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
            syncDynamicToolbarItems()
            updateResponsiveSidebarCollapseIfNeeded()
        } else {
            applyStoredInspectorWidth(animated: false)
            syncDynamicToolbarItems()
            updateInspectorTabStripMaxWidth()
            Task { @MainActor [weak self] in
                await self?.store.refreshActiveInspectorContent()
            }
        }
    }

    private func scheduleDeferredOffscreenInspectorTeardown(generation: UInt64) {
        pendingInspectorTeardownTask?.cancel()
        pendingInspectorTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.isObservingWindowState,
                  self.inspectorTransitionGeneration == generation,
                  self.inspectorSplitItem.isCollapsed,
                  !self.isInspectorTransitionAnimating else {
                return
            }
            if self.inspectorHostState.isVisible {
                self.inspectorHostState.isVisible = false
            }
        }
    }

    func observeInspectorOpenState() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            _ = store.sidePanel.isActiveScopeOpen
            _ = store.workspacePanel
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                let desiredOpen = (self.store.workspacePanel == .conversation) && self.store.sidePanel.isActiveScopeOpen
                let desiredCollapsed = !desiredOpen
                let isScopeSwitch = self.store.sidePanel.lastOpenTransitionWasScopeSwitch
                if isScopeSwitch,
                   let width = self.window?.frame.width,
                   width > 0,
                   width < Self.sidebarAutoCollapseWidth {
                    self.inspectorAutoCollapsedForNarrowWidth = desiredOpen
                    if !self.inspectorSplitItem.isCollapsed {
                        self.applyInspectorCollapsed(
                            true,
                            animated: false,
                            persistModelState: false,
                            allowSidebarAutoRestoreAnimation: false
                        )
                    }
                    self.observeInspectorOpenState()
                    return
                }
                // Short-circuit when `handleStageContextDidChange()` already snapped Inspector
                // synchronously on Frame 0 so we never trigger redundant post-switch re-layout.
                if self.inspectorSplitItem.isCollapsed == desiredCollapsed
                    && !self.isInspectorTransitionAnimating
                    && self.inspectorHostState.isVisible == desiredOpen {
                    self.observeInspectorOpenState()
                    return
                }
                if self.isInspectorTransitionAnimating && self.isInspectorCollapseAnimating == desiredCollapsed {
                    self.observeInspectorOpenState()
                    return
                }
                let shouldAnimate = !isScopeSwitch
                if !desiredCollapsed {
                    self.inspectorAutoCollapsedForNarrowWidth = false
                }
                self.applyInspectorCollapsed(
                    desiredCollapsed,
                    animated: shouldAnimate,
                    allowSidebarAutoRestoreAnimation: shouldAnimate
                )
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
            _ = store.shortcuts.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                if !self.isInspectorTransitionAnimating {
                    self.refreshNativeToolbarToggleAppearance()
                }
                self.observeToolbarToggleBadges()
            }
        }
    }

    func refreshNativeToolbarToggleAppearance() {
        let isDark = window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette = preferences.resolvedPalette(for: isDark ? .dark : .light)
        window?.backgroundColor = NSColor(palette.canvas)
        var needsDotRetry = false

        if let searchItem = commandPaletteToolbarItem {
            let searchTitle = OrbitL10n.tr("Search")
            let searchChord = store.shortcuts.effectiveChord(for: .commandPalette).macDisplayString
            searchItem.label = searchTitle
            searchItem.toolTip = searchChord.isEmpty ? searchTitle : "\(searchTitle) (\(searchChord))"
        }

        if let actionsItem = conversationActionsToolbarItem {
            actionsItem.label = OrbitL10n.tr("Actions")
            actionsItem.toolTip = OrbitL10n.tr("Conversation Actions")
        }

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
            overviewItem.label = OrbitL10n.tr("Overview")
            if overviewItem.image == nil || overviewItem.image?.isTemplate == false {
                overviewItem.image = Self.makeNativeToolbarSymbolImage(
                    systemName: "list.bullet",
                    accessibilityDescription: OrbitL10n.tr("Overview")
                )
            }
            if !syncToolbarToggleDot(
                dotColor: dotNSColor,
                action: #selector(handleToggleOverviewToolbar(_:)),
                storedDotView: &overviewDotBadgeView
            ) {
                needsDotRetry = true
            }
            let overviewChord = store.shortcuts.effectiveChord(for: .toggleOverviewHud).macDisplayString
            let overviewBase = overviewChord.isEmpty
                ? OrbitL10n.tr("Toggle Overview")
                : "\(OrbitL10n.tr("Toggle Overview")) (\(overviewChord))"
            switch tone {
            case .none:
                overviewItem.toolTip = overviewBase
            case .approval:
                overviewItem.toolTip = "\(overviewBase) — \(OrbitL10n.tr("Pending approval"))"
            case .running:
                overviewItem.toolTip = "\(overviewBase) — \(OrbitL10n.tr("Active background work"))"
            case .goal:
                overviewItem.toolTip = "\(overviewBase) — \(OrbitL10n.tr("Goal or timer active"))"
            }
        }

        if let inspectorItem = inspectorToolbarItem {
            let isConversation = store.workspacePanel == .conversation
            let isOpen = isConversation && store.sidePanel.isActiveScopeOpen && !inspectorSplitItem.isCollapsed
            let hasUnseen = isConversation && !isOpen && !store.sidePanel.unseenTabIDs.isEmpty
            inspectorItem.isEnabled = isConversation
            inspectorItem.label = OrbitL10n.tr("Inspector")
            if inspectorItem.image == nil || inspectorItem.image?.isTemplate == false {
                inspectorItem.image = Self.makeNativeToolbarSymbolImage(
                    systemName: "sidebar.right",
                    accessibilityDescription: OrbitL10n.tr("Inspector")
                )
            }
            if !syncToolbarToggleDot(
                dotColor: hasUnseen ? NSColor(palette.accentSky) : nil,
                action: #selector(handleToggleInspectorToolbar(_:)),
                storedDotView: &inspectorDotBadgeView
            ) {
                needsDotRetry = true
            }
            let inspectorChord = store.shortcuts.effectiveChord(for: .toggleSidePanel).macDisplayString
            let inspectorBase = inspectorChord.isEmpty
                ? OrbitL10n.tr("Toggle Inspector")
                : "\(OrbitL10n.tr("Toggle Inspector")) (\(inspectorChord))"
            inspectorItem.toolTip = hasUnseen
                ? "\(inspectorBase) — \(OrbitL10n.tr("Unseen updates"))"
                : inspectorBase
        }

        if needsDotRetry && !hasScheduledToolbarDotRetry {
            hasScheduledToolbarDotRetry = true
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                self.hasScheduledToolbarDotRetry = false
                self.refreshNativeToolbarToggleAppearance()
            }
        }
    }

    private func syncToolbarToggleDot(
        dotColor: NSColor?,
        action: Selector,
        storedDotView: inout OrbitToolbarToggleDotView?
    ) -> Bool {
        guard let dotColor else {
            storedDotView?.isHidden = true
            return true
        }
        guard let button = findToolbarButton(forAction: action) else {
            return false
        }
        let dot: OrbitToolbarToggleDotView
        if let existing = storedDotView, existing.superview === button {
            dot = existing
        } else {
            storedDotView?.removeFromSuperview()
            let created = OrbitToolbarToggleDotView()
            created.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(created)
            NSLayoutConstraint.activate([
                created.widthAnchor.constraint(equalToConstant: OrbitToolbarToggleDotView.diameter),
                created.heightAnchor.constraint(equalToConstant: OrbitToolbarToggleDotView.diameter),
                created.topAnchor.constraint(equalTo: button.topAnchor, constant: OrbitToolbarToggleDotView.edgeInset),
                created.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -OrbitToolbarToggleDotView.edgeInset),
            ])
            storedDotView = created
            dot = created
        }
        dot.dotColor = dotColor
        dot.isHidden = false
        return true
    }

    private func findToolbarButton(forAction action: Selector) -> NSButton? {
        guard let root = window?.contentView?.superview else { return nil }
        func search(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.target === self, button.action == action {
                return button
            }
            for subview in view.subviews {
                if let match = search(subview) {
                    return match
                }
            }
            return nil
        }
        return search(root)
    }

    private static func makeNativeToolbarSymbolImage(
        systemName: String,
        accessibilityDescription: String
    ) -> NSImage? {
        guard let base = NSImage(systemSymbolName: systemName, accessibilityDescription: accessibilityDescription) else {
            return nil
        }
        // Keep the pure template SF Symbol intact so AppKit renders it at native toolbar scale,
        // weight, tint, and Liquid Glass vibrancy whether or not a status dot overlay is shown.
        base.isTemplate = true
        return base
    }
}

/// Non-interactive status indicator dot overlaid inside a bordered `NSToolbarButton`
/// without altering its template SF Symbol image, scale, or intrinsic layout bounds.
final class OrbitToolbarToggleDotView: NSView {
    static let diameter: CGFloat = 6
    static let edgeInset: CGFloat = 6

    var dotColor: NSColor = .clear {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Self.diameter * 0.5
        layer?.masksToBounds = true
        layer?.zPosition = 10
        setAccessibilityElement(false)
        setAccessibilityHidden(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = Self.diameter * 0.5
        layer?.masksToBounds = true
        layer?.zPosition = 10
        layer?.backgroundColor = dotColor.cgColor
        CATransaction.commit()
    }
}
