import AppKit
import Observation
import QuartzCore
import SwiftUI

// MARK: - 120Hz ProMotion Display-Link Split Divider Animator (Exact Target Width, Zero 320pt Teleport)

/// Drives `NSSplitView.setPosition(_:ofDividerAt: 1)` on macOS 14+ `NSView.displayLink` at up to
/// 120Hz using Apple's `(0.22, 1.0, 0.36, 1.0)` deceleration curve across the exact
/// `startWidth → targetWidth` span — completely eliminating AppKit's `NSSplitViewItem.animator().isCollapsed`
/// bug where expanding stops halfway at `minimumThickness` (320pt) and teleports the rest after completion.
@MainActor
final class OrbitSplitSlideDisplayLinkDriver: NSObject {
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var safetyWorkItem: DispatchWorkItem?
    private var startMediaTime: CFTimeInterval = 0
    private var duration: CFTimeInterval = 0.24
    private var onFrame: ((CGFloat) -> Void)?
    private var onComplete: (() -> Void)?
    private var isStopped: Bool = false
    private var hasReceivedDisplayLinkTick: Bool = false

    /// Evaluates a smooth macOS split-drawer cubic-bezier `(0.25, 0.88, 0.32, 1.0)` ease-out curve for `t ∈ [0, 1]`.
    static func easeOutApple(_ t: Double) -> CGFloat {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let x1 = 0.25, y1 = 0.88, x2 = 0.32, y2 = 1.0
        var u = t
        for _ in 0..<6 {
            let inv = 1.0 - u
            let x = 3.0 * inv * inv * u * x1 + 3.0 * inv * u * u * x2 + u * u * u
            let dx = 3.0 * inv * inv * x1 + 6.0 * inv * u * (x2 - x1) + 3.0 * u * u * (1.0 - x2)
            if abs(dx) < 1e-6 { break }
            u = min(1.0, max(0.0, u - (x - t) / dx))
        }
        let inv = 1.0 - u
        let y = 3.0 * inv * inv * u * y1 + 3.0 * inv * u * u * y2 + u * u * u
        return CGFloat(min(1.0, max(0.0, y)))
    }

    func start(
        attachedTo view: NSView,
        duration: TimeInterval,
        onFrame: @escaping @MainActor (CGFloat) -> Void,
        onComplete: @escaping @MainActor () -> Void
    ) {
        stop()
        isStopped = false
        hasReceivedDisplayLinkTick = false
        self.duration = max(0.01, duration)
        self.onFrame = onFrame
        self.onComplete = onComplete
        self.startMediaTime = CACurrentMediaTime()

        let link = view.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link

        // Headless virtual displays (e.g. CI VMs without hardware VSync) never fire `NSView.displayLink`;
        // run a lightweight 60Hz RunLoop fallback timer that self-cancels on the first hardware VSync tick.
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isStopped, !self.hasReceivedDisplayLinkTick else { return }
                self.advanceAnimationTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.fallbackTimer = timer

        let safety = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.finishIfRunning()
            }
        }
        self.safetyWorkItem = safety
        DispatchQueue.main.asyncAfter(deadline: .now() + self.duration + 0.14, execute: safety)
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        if !hasReceivedDisplayLinkTick {
            hasReceivedDisplayLinkTick = true
            fallbackTimer?.invalidate()
            fallbackTimer = nil
        }
        advanceAnimationTick()
    }

    private func advanceAnimationTick() {
        guard !isStopped else { return }
        let elapsed = max(0, CACurrentMediaTime() - startMediaTime)
        let rawT = min(1.0, elapsed / duration)
        let eased = Self.easeOutApple(rawT)
        onFrame?(eased)
        if rawT >= 1.0 {
            finishIfRunning()
        }
    }

    private func finishIfRunning() {
        guard !isStopped else { return }
        let complete = onComplete
        let frame = onFrame
        stop()
        frame?(1.0)
        complete?()
    }

    func stop() {
        isStopped = true
        safetyWorkItem?.cancel()
        safetyWorkItem = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        displayLink?.invalidate()
        displayLink = nil
        onFrame = nil
        onComplete = nil
    }

    deinit {
        fallbackTimer?.invalidate()
        displayLink?.invalidate()
        safetyWorkItem?.cancel()
    }
}

// MARK: - MainWorkspaceWindowController: Responsive Split Layout, Buffered Live Resize & Unified Toolbar

extension MainWorkspaceWindowController {
    private static let isRunningUnderXCTest: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    private var shouldSuppressAnimationsForReduceMotion: Bool {
        !Self.isRunningUnderXCTest && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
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
        //    `workbenchTrackingSeparator` ONLY while Inspector is open or actively expanding
        //    (pre-inserted on Tick 0 before slide animation begins so Tahoe never re-layouts
        //    the toolbar mid-slide; top-right keeps ONLY `◫` when closed).
        let isExpandingInspector = isInspectorTransitionAnimating && !isInspectorCollapseAnimating
        let showInspectorHeaderItems = (!inspectorSplitItem.isCollapsed || isExpandingInspector)
            && !isInspectorCollapseAnimating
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
        updateTitleBreadcrumbMaxWidth()
    }

    func resolvedTitleBreadcrumbMaxWidth(
        explicitStageWidth: CGFloat? = nil,
        sidebarCollapsed: Bool? = nil,
        inspectorCollapsed: Bool? = nil
    ) -> CGFloat {
        let effectiveSidebarCollapsed = sidebarCollapsed ?? sidebarSplitItem.isCollapsed
        let effectiveInspectorCollapsed: Bool = {
            if let explicit = inspectorCollapsed {
                return explicit
            }
            return isInspectorTransitionAnimating ? isInspectorCollapseAnimating : inspectorSplitItem.isCollapsed
        }()
        let liveStageWidth: CGFloat = {
            if let explicit = explicitStageWidth, explicit > 1 {
                return explicit
            }
            let panes = splitViewController.splitView.arrangedSubviews
            if panes.count >= 2, panes[1].frame.width >= Self.minStageWidth - 1 {
                return panes[1].frame.width
            }
            if let predicted = predictedStageWidth(
                sidebarCollapsed: effectiveSidebarCollapsed,
                inspectorCollapsed: effectiveInspectorCollapsed
            ) {
                return predicted
            }
            return Self.defaultWindowSize.width - Self.defaultSidebarWidth
        }()
        // Reserve space inside the Stage toolbar segment so `titleBreadcrumb` + `[☰ ···]` (and
        // traffic lights + `[◧ 🔍]` when sidebar is collapsed, or `[◫]` when Inspector is closed)
        // ALWAYS stay strictly left of `workbenchTrackingSeparator` (Divider 1) without colliding.
        let leadingReserve: CGFloat = effectiveSidebarCollapsed ? 184 : 0
        let trailingReserve: CGFloat = effectiveInspectorCollapsed ? 192 : 144
        return min(
            OrbitMacToolbarBreadcrumbView.maxPreferredWidth,
            max(80, floor(liveStageWidth - leadingReserve - trailingReserve))
        )
    }

    func updateTitleBreadcrumbMaxWidth(
        explicitStageWidth: CGFloat? = nil,
        sidebarCollapsed: Bool? = nil,
        inspectorCollapsed: Bool? = nil
    ) {
        guard let constraint = titleBreadcrumbMaxWidthConstraint else { return }
        let target = resolvedTitleBreadcrumbMaxWidth(
            explicitStageWidth: explicitStageWidth,
            sidebarCollapsed: sidebarCollapsed,
            inspectorCollapsed: inspectorCollapsed
        )
        if abs(constraint.constant - target) >= 1.0 {
            constraint.constant = target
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
        // Tahoe floating Liquid Glass sidebar insets (0pt divider 0) cancel out to 0.0pt!
        if panes.count >= 3, panes[1].frame.width > 1 {
            let liveDivider0: CGFloat = sidebarSplitItem.isCollapsed
                ? 0
                : max(0, panes[1].frame.minX - panes[0].frame.maxX)
            let currentSidebarOccupied: CGFloat = sidebarSplitItem.isCollapsed
                ? 0
                : (panes[0].frame.width + liveDivider0)
            let targetSidebarOccupied: CGFloat = sidebarCollapsed
                ? 0
                : (resolvedSidebarW + liveDivider0)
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
            && !shouldSuppressAnimationsForReduceMotion
        if shouldAnimate {
            let duration: TimeInterval = 0.22
            let animStartMediaTime = CACurrentMediaTime()
            sidebarTransitionGeneration &+= 1
            let sidebarGen = sidebarTransitionGeneration
            isSidebarTransitionAnimating = true
            let predictedTargetStageW = predictedStageWidth(
                sidebarCollapsed: collapsed,
                inspectorCollapsed: inspectorSplitItem.isCollapsed
            )
            if let predictedTargetStageW {
                updateTitleBreadcrumbMaxWidth(
                    explicitStageWidth: predictedTargetStageW,
                    sidebarCollapsed: collapsed
                )
            }
            let stageGen: UInt64? = predictedTargetStageW.map { targetStageWidth in
                stageController.beginSplitTransition(
                    targetStageWidth: targetStageWidth,
                    duration: duration
                )
            }
            let finishSidebarSplitTransition: @MainActor (MainWorkspaceWindowController) -> Void = { owner in
                guard owner.isObservingWindowState else { return }
                if owner.sidebarTransitionGeneration == sidebarGen {
                    owner.isSidebarTransitionAnimating = false
                }
                if let stageGen {
                    owner.stageController.endSplitTransition(generation: stageGen)
                }
                owner.updateTitleBreadcrumbMaxWidth()
            }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                sidebarSplitItem.animator().isCollapsed = collapsed
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isObservingWindowState else { return }
                    let remaining = duration - (CACurrentMediaTime() - animStartMediaTime)
                    if Self.isRunningUnderXCTest && remaining > 0.04 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                            MainActor.assumeIsolated {
                                guard let self else { return }
                                finishSidebarSplitTransition(self)
                            }
                        }
                    } else {
                        finishSidebarSplitTransition(self)
                    }
                }
            })
        } else {
            sidebarTransitionGeneration &+= 1
            isSidebarTransitionAnimating = false
            stageController.endSplitTransition()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sidebarSplitItem.isCollapsed = collapsed
            splitViewController.splitView.layoutSubtreeIfNeeded()
            CATransaction.commit()
            _ = stageController.syncOverviewLayout(deferStoreMutations: false)
            updateTitleBreadcrumbMaxWidth()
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
              !isSidebarTransitionAnimating,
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
        if panes.count >= 2, panes[1].frame.width >= Self.minStageWidth - 1 {
            updateTitleBreadcrumbMaxWidth(explicitStageWidth: panes[1].frame.width)
        }

        // During 120Hz live divider/window dragging (`inLiveResize` or modal `.eventTracking`),
        // immediately cancel any programmatic split lock, activate coarse TextKit bucketing for
        // BOTH Sidebar and Inspector divider drags, and flush cleanly once dragging ends.
        let isTrackingDrag = isWindowInLiveResize || RunLoop.main.currentMode == .eventTracking
        if isTrackingDrag {
            cancelInspectorSlideDriverIfNeeded()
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
                        self.updateTitleBreadcrumbMaxWidth()
                        self.stageController.finishLiveSplitDividerDrag()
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
        let initialPanes = splitView.arrangedSubviews
        guard initialPanes.count >= 3,
              !inspectorSplitItem.isCollapsed,
              let targetWidth = computeTargetInspectorWidth() else {
            return
        }
        if abs(initialPanes[2].frame.width - targetWidth) < 2 {
            return
        }
        splitView.layoutSubtreeIfNeeded()
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3,
              abs(panes[2].frame.width - targetWidth) >= 2 else {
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
        let isVisuallyCollapsed = isInspectorTransitionAnimating
            ? isInspectorCollapseAnimating
            : inspectorSplitItem.isCollapsed
        if let scope = store.activeInspectorScope {
            inspectorAutoCollapsedForNarrowWidth = false
            if isVisuallyCollapsed && store.sidePanel.tabs.isEmpty {
                store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = true
            }
            setInspectorCollapsed(!isVisuallyCollapsed)
        } else {
            setInspectorCollapsed(!isVisuallyCollapsed)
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
    func cancelInspectorSlideDriverIfNeeded() {
        inspectorSlideDriver?.stop()
        inspectorSlideDriver = nil
        let minW = CGFloat(OrbitSidePanelScopeModel.minWidth)
        if abs(inspectorSplitItem.minimumThickness - minW) > 0.5 {
            inspectorSplitItem.minimumThickness = minW
        }
        if !inspectorSplitItem.canCollapse {
            inspectorSplitItem.canCollapse = true
        }
    }

    func handleStageContextDidChange() {
        guard isObservingWindowState else { return }

        // Cancel any in-flight split transition, delayed teardown, or stale refresh from the
        // previous conversation so animations/tasks never bleed across a scope switch.
        cancelInspectorSlideDriverIfNeeded()
        if isInspectorTransitionAnimating
            || isInspectorCollapseAnimating
            || isSidebarTransitionAnimating
            || stageController.isSplitTransitionActive
            || inspectorContainerController.isWidthLockedForSlide {
            inspectorTransitionGeneration &+= 1
            sidebarTransitionGeneration &+= 1
            isInspectorTransitionAnimating = false
            isInspectorCollapseAnimating = false
            isSidebarTransitionAnimating = false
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
            && !shouldSuppressAnimationsForReduceMotion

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
        let shouldRestoreSidebar: Bool = {
            guard collapsed,
                  allowSidebarAutoRestoreAnimation,
                  sidebarAutoCollapsedForNarrowWidth,
                  sidebarSplitItem.isCollapsed,
                  let width = window?.frame.width,
                  width >= Self.sidebarAutoRestoreWidth else {
                return false
            }
            return (width - Self.minSidebarWidth) >= Self.minStageWidth
        }()
        let willSidebarBeCollapsed: Bool = {
            if shouldYieldSidebar { return true }
            if shouldRestoreSidebar { return false }
            return sidebarSplitItem.isCollapsed
        }()
        let futureInspectorWidth: CGFloat? = collapsed
            ? 0
            : computeTargetInspectorWidth(assumingSidebarCollapsed: willSidebarBeCollapsed)

        let livePanes = splitViewController.splitView.arrangedSubviews
        let currentLiveInspectorWidth: CGFloat = (!inspectorSplitItem.isCollapsed && livePanes.count >= 3)
            ? max(0, livePanes[2].frame.width)
            : 0
        let targetSlideWidth: CGFloat = collapsed ? 0 : (futureInspectorWidth ?? CGFloat(OrbitSidePanelScopeModel.defaultWidth))
        let needsSplitStateChange = (inspectorSplitItem.isCollapsed != collapsed)
            || (isInspectorTransitionAnimating && isInspectorCollapseAnimating != collapsed)
            || (abs(currentLiveInspectorWidth - targetSlideWidth) >= 1.5 && isInspectorTransitionAnimating)

        if !collapsed {
            if !shouldAnimate && shouldYieldSidebar {
                yieldLeadingSidebarForInspectorIfNeeded(animated: false)
            }
            isInspectorCollapseAnimating = false
            // Mount Inspector BEFORE locking width so `lockWidthForSlide` lays out the real
            // SwiftUI workbench at `targetSlideWidth` offscreen (not `Color.clear`) prior to Frame 1.
            if !inspectorHostState.isVisible {
                inspectorHostState.isVisible = true
            }
            if shouldAnimate, needsSplitStateChange {
                inspectorContainerController.lockWidthForSlide(targetSlideWidth)
            }
            if inspectorSplitItem.isCollapsed {
                preApplyStoredInspectorWidthBeforeExpand(assumingSidebarCollapsed: willSidebarBeCollapsed)
            }
        }
        if needsSplitStateChange {
            cancelInspectorSlideDriverIfNeeded()
            if shouldAnimate {
                inspectorTransitionGeneration &+= 1
                let inspGen = inspectorTransitionGeneration
                let fullSpan = max(CGFloat(OrbitSidePanelScopeModel.minWidth), collapsed ? max(currentLiveInspectorWidth, CGFloat(OrbitSidePanelScopeModel.clampWidth(store.sidePanel.panelWidth))) : targetSlideWidth)
                let distanceRatio = min(1.0, max(0.35, abs(targetSlideWidth - currentLiveInspectorWidth) / fullSpan))
                let duration: TimeInterval = 0.26 * Double(distanceRatio)
                isInspectorTransitionAnimating = true
                isInspectorCollapseAnimating = collapsed

                // Tick 0 (pre-animation commit): settle toolbar tab strip, Inspector width lock,
                // and Stage's zero-reflow locked lane BEFORE starting the 120Hz display-link clock
                // on the next RunLoop turn so cold SwiftUI builds and Tahoe Liquid Glass toolbar
                // updates NEVER burn Frame 0..N of the slide!
                if collapsed {
                    syncDynamicToolbarItems()
                    refreshNativeToolbarToggleAppearance()
                    let lockW = max(
                        CGFloat(OrbitSidePanelScopeModel.minWidth),
                        currentLiveInspectorWidth >= 1 ? currentLiveInspectorWidth : CGFloat(OrbitSidePanelScopeModel.clampWidth(store.sidePanel.panelWidth))
                    )
                    inspectorContainerController.lockWidthForSlide(lockW)
                } else {
                    syncDynamicToolbarItems()
                    updateInspectorTabStripMaxWidth(explicitInspectorWidth: targetSlideWidth)
                    refreshNativeToolbarToggleAppearance()
                }
                if shouldYieldSidebar, currentSidebarWidth >= Self.minSidebarWidth - 1 {
                    lastNonCollapsedSidebarWidth = currentSidebarWidth
                }
                let predictedTargetStageW = predictedStageWidth(
                    sidebarCollapsed: willSidebarBeCollapsed,
                    inspectorCollapsed: collapsed,
                    targetInspectorWidth: collapsed ? 0 : targetSlideWidth
                )
                if let predictedTargetStageW {
                    updateTitleBreadcrumbMaxWidth(
                        explicitStageWidth: predictedTargetStageW,
                        sidebarCollapsed: willSidebarBeCollapsed,
                        inspectorCollapsed: collapsed
                    )
                }
                let stageGen: UInt64? = predictedTargetStageW.map { targetStageWidth in
                    stageController.beginSplitTransition(
                        targetStageWidth: targetStageWidth,
                        duration: duration
                    )
                }

                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.isObservingWindowState,
                          self.inspectorTransitionGeneration == inspGen else {
                        return
                    }
                    let splitView = self.splitViewController.splitView
                    let panes = splitView.arrangedSubviews
                    guard panes.count >= 3 else {
                        self.isInspectorTransitionAnimating = false
                        self.isInspectorCollapseAnimating = false
                        if let stageGen {
                            self.stageController.endSplitTransition(generation: stageGen)
                        }
                        self.inspectorContainerController.unlockWidthAfterSlide()
                        return
                    }

                    let startWidth: CGFloat = self.inspectorSplitItem.isCollapsed ? 0 : max(0, panes[2].frame.width)
                    let endWidth: CGFloat = collapsed ? 0 : targetSlideWidth

                    // Temporarily lift `canCollapse` & `minimumThickness` strictly during the 120Hz
                    // slide so `setPosition(_:ofDividerAt: 1)` glides across the entire `0 ↔ targetWidth`
                    // span without AppKit stopping at 320pt or auto-collapsing near 0pt.
                    self.isSyncingInspectorCollapse = true
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.inspectorSplitItem.canCollapse = false
                    self.inspectorSplitItem.minimumThickness = 0
                    if self.inspectorSplitItem.isCollapsed {
                        self.inspectorSplitItem.isCollapsed = false
                        let initialDividerX = max(Self.minStageWidth, splitView.bounds.width - splitView.dividerThickness)
                        splitView.setPosition(initialDividerX, ofDividerAt: 1)
                        splitView.layoutSubtreeIfNeeded()
                    }
                    CATransaction.commit()
                    self.isSyncingInspectorCollapse = false

                    if shouldYieldSidebar || shouldRestoreSidebar {
                        NSAnimationContext.runAnimationGroup { context in
                            context.duration = duration
                            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                            self.sidebarAutoCollapsedForNarrowWidth = shouldYieldSidebar
                            self.isUpdatingResponsiveSidebar = true
                            self.sidebarSplitItem.animator().isCollapsed = shouldYieldSidebar
                            self.isUpdatingResponsiveSidebar = false
                        }
                    }

                    let driver = OrbitSplitSlideDisplayLinkDriver()
                    self.inspectorSlideDriver = driver
                    driver.start(
                        attachedTo: splitView,
                        duration: duration,
                        onFrame: { [weak self] eased in
                            guard let self,
                                  self.isObservingWindowState,
                                  self.inspectorTransitionGeneration == inspGen else {
                                return
                            }
                            let liveSplit = self.splitViewController.splitView
                            let livePanes = liveSplit.arrangedSubviews
                            guard livePanes.count >= 3 else { return }
                            let liveInspectorW = max(0, startWidth + (endWidth - startWidth) * eased)
                            let sidebarEdge: CGFloat = self.sidebarSplitItem.isCollapsed ? 0 : livePanes[0].frame.maxX
                            let minDividerX = sidebarEdge + Self.minStageWidth
                            let dividerX = max(
                                minDividerX,
                                liveSplit.bounds.width - liveInspectorW - liveSplit.dividerThickness
                            )
                            self.isSyncingInspectorCollapse = true
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            liveSplit.setPosition(dividerX, ofDividerAt: 1)
                            liveSplit.layoutSubtreeIfNeeded()
                            CATransaction.commit()
                            self.isSyncingInspectorCollapse = false
                        },
                        onComplete: { [weak self] in
                            guard let self,
                                  self.isObservingWindowState,
                                  self.inspectorTransitionGeneration == inspGen else {
                                return
                            }
                            self.inspectorSlideDriver = nil
                            self.isSyncingInspectorCollapse = true
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            if collapsed {
                                self.inspectorContainerController.view.isHidden = true
                                self.inspectorSplitItem.canCollapse = true
                                self.inspectorSplitItem.isCollapsed = true
                                self.inspectorSplitItem.minimumThickness = CGFloat(OrbitSidePanelScopeModel.minWidth)
                            } else {
                                self.inspectorSplitItem.minimumThickness = CGFloat(OrbitSidePanelScopeModel.minWidth)
                                self.inspectorSplitItem.canCollapse = true
                            }
                            CATransaction.commit()
                            self.isSyncingInspectorCollapse = false

                            self.isInspectorTransitionAnimating = false
                            self.isInspectorCollapseAnimating = false
                            if collapsed {
                                self.inspectorContainerController.unlockWidthAfterSlide()
                                if let stageGen {
                                    self.stageController.endSplitTransition(generation: stageGen)
                                }
                                self.syncDynamicToolbarItems()
                                self.refreshNativeToolbarToggleAppearance()
                                if !shouldRestoreSidebar {
                                    self.updateResponsiveSidebarCollapseIfNeeded()
                                }
                                self.scheduleDeferredOffscreenInspectorTeardown(generation: inspGen)
                            } else {
                                // Divider 1 already landed on exact `targetSlideWidth` (0pt delta).
                                self.applyStoredInspectorWidth(animated: false)
                                self.inspectorContainerController.unlockWidthAfterSlide()
                                if let stageGen {
                                    self.stageController.endSplitTransition(generation: stageGen)
                                }
                                self.syncDynamicToolbarItems()
                                self.updateTitleBreadcrumbMaxWidth()
                                self.updateInspectorTabStripMaxWidth()
                                self.refreshNativeToolbarToggleAppearance()
                            }
                        }
                    )
                }
            } else {
                isSyncingInspectorCollapse = true
                inspectorTransitionGeneration &+= 1
                isInspectorTransitionAnimating = false
                isInspectorCollapseAnimating = false
                stageController.endSplitTransition()
                if collapsed {
                    inspectorContainerController.view.isHidden = true
                }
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
                isSyncingInspectorCollapse = false
                if collapsed {
                    updateResponsiveSidebarCollapseIfNeeded(animated: allowSidebarAutoRestoreAnimation)
                }
            }
        } else {
            // Cancel any queued Tick-1 or in-flight transition cleanly when the user rapidly
            // double-toggles back to the current split state before the animation begins.
            if isInspectorTransitionAnimating {
                cancelInspectorSlideDriverIfNeeded()
                inspectorTransitionGeneration &+= 1
                isInspectorTransitionAnimating = false
                isInspectorCollapseAnimating = false
                stageController.endSplitTransition()
                if collapsed {
                    inspectorContainerController.view.isHidden = true
                }
                inspectorContainerController.unlockWidthAfterSlide()
                syncDynamicToolbarItems()
                refreshNativeToolbarToggleAppearance()
            } else if inspectorContainerController.isWidthLockedForSlide {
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
            if inspectorHostState.isVisible == collapsed && !isInspectorCollapseAnimating && !shouldAnimate {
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
            let refreshDelayNs: UInt64 = shouldAnimate ? 270_000_000 : 0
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

    /// Keeps a freshly collapsed Inspector workbench warm offscreen (`view.isHidden == true`,
    /// 0 GPU draw cost) for 20s idle — matching `OrbitMacStageOverviewPanel`'s warm park — so
    /// re-opening the Right Side Panel slides in at 120fps with 0ms SwiftUI cold-build hitch,
    /// while scope switches, window close, 20s idle, or OS memory pressure still release it cleanly.
    static let parkedInspectorIdleTeardownDelayNs: UInt64 = 20_000_000_000

    func teardownParkedInspectorIfHidden() {
        guard inspectorSplitItem.isCollapsed,
              !isInspectorTransitionAnimating,
              inspectorContainerController.view.isHidden else {
            return
        }
        pendingInspectorTeardownTask?.cancel()
        pendingInspectorTeardownTask = nil
        if inspectorHostState.isVisible {
            inspectorHostState.isVisible = false
        }
    }

    private func scheduleDeferredOffscreenInspectorTeardown(generation: UInt64) {
        pendingInspectorTeardownTask?.cancel()
        pendingInspectorTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.parkedInspectorIdleTeardownDelayNs)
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
                // synchronously on Frame 0 (or Inspector is already collapsed & warm-parked offscreen)
                // so we never trigger redundant post-switch re-layout.
                if self.inspectorSplitItem.isCollapsed == desiredCollapsed
                    && !self.isInspectorTransitionAnimating {
                    let alreadySynced: Bool = desiredOpen
                        ? (self.inspectorHostState.isVisible && !self.inspectorContainerController.view.isHidden)
                        : (self.inspectorContainerController.view.isHidden
                            && (!isScopeSwitch || !self.inspectorHostState.isVisible))
                    if alreadySynced {
                        self.observeInspectorOpenState()
                        return
                    }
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
            let isEffectivelyOpen = isInspectorTransitionAnimating
                ? !isInspectorCollapseAnimating
                : !inspectorSplitItem.isCollapsed
            let isOpen = isConversation && store.sidePanel.isActiveScopeOpen && isEffectivelyOpen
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
