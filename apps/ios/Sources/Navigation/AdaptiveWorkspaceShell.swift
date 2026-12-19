import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

private enum ShellPresentedModal: Identifiable, Equatable {
    case destination(OrbitSheetDestination, presentationId: UInt64)
    case workspaceScripts(hostId: String, workspaceId: String, title: String, presentationId: UInt64)
    case worktreeHandoff(hostId: String?, workspaceId: String, presentationId: UInt64)
    case contextOccupancy(presentationId: UInt64)
    case subagentInspector(OrbitSubagentInspectorTarget, presentationId: UInt64)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.destination(left, _), .destination(right, _)):
            return left == right
        case let (.workspaceScripts(leftHost, leftWorkspace, leftTitle, _),
                  .workspaceScripts(rightHost, rightWorkspace, rightTitle, _)):
            return leftHost == rightHost && leftWorkspace == rightWorkspace && leftTitle == rightTitle
        case let (.worktreeHandoff(leftHost, leftWorkspace, _),
                  .worktreeHandoff(rightHost, rightWorkspace, _)):
            return leftHost == rightHost && leftWorkspace == rightWorkspace
        case (.contextOccupancy, .contextOccupancy):
            return true
        case let (.subagentInspector(left, _), .subagentInspector(right, _)):
            return left == right
        default:
            return false
        }
    }

    var id: String {
        switch self {
        case let .destination(dest, pid):
            return "dest:\(dest.id):\(pid)"
        case let .workspaceScripts(hid, wid, _, pid):
            return "scripts:\(hid):\(wid):\(pid)"
        case let .worktreeHandoff(hid, wid, pid):
            return "handoff:\(hid ?? ""):\(wid):\(pid)"
        case let .contextOccupancy(pid):
            return "contextOccupancy:\(pid)"
        case let .subagentInspector(target, pid):
            return "subagent:\(target.id):\(pid)"
        }
    }

    var presentationId: UInt64 {
        switch self {
        case let .destination(_, pid): return pid
        case let .workspaceScripts(_, _, _, pid): return pid
        case let .worktreeHandoff(_, _, pid): return pid
        case let .contextOccupancy(pid): return pid
        case let .subagentInspector(_, pid): return pid
        }
    }

    var isFullScreenCover: Bool {
        switch self {
        case .destination(.settings, _), .destination(.automations, _), .destination(.archivedThreads, _):
            return true
        default:
            return false
        }
    }

    var presentationDetents: Set<PresentationDetent> {
        switch self {
        case .contextOccupancy, .destination(.sessionOverview, _), .destination(.workspaceSessionDirectory, _):
            return [.medium, .large]
        default:
            return [.large]
        }
    }

    var storeDestination: OrbitSheetDestination? {
        if case let .destination(dest, _) = self {
            return dest
        }
        return nil
    }

    var subagentInspectorTarget: OrbitSubagentInspectorTarget? {
        if case let .subagentInspector(target, _) = self {
            return target
        }
        return nil
    }
}

private struct ShellStoreSheetRequest: Equatable {
    let destination: OrbitSheetDestination?
    let pending: [OrbitSheetDestination]
}

struct AdaptiveWorkspaceShell: View {
    @ObservedObject var store: OrbitIosStore
    @Binding var appearanceRaw: String

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.orbitInjectedReservedRegions) private var injectedReservedRegions

    @State private var primaryStageDockMetrics = OrbitStageDockMetrics()
    @State private var keyboardObserver = OrbitKeyboardMetricsObserver()
    @State private var unshrunkViewportSize: CGSize = .zero
    @State private var unshrunkReservedRegions: [OrbitReservedRegion] = []
    @State private var nextPresentationId: UInt64 = 1
    @State private var presentedModal: ShellPresentedModal?
    @State private var appearedPresentationId: UInt64?
    @State private var dismissingPresentationId: UInt64?
    @State private var lastStoreSheetRequest = ShellStoreSheetRequest(destination: nil, pending: [])
    @State private var lastSubagentInspectorTarget: OrbitSubagentInspectorTarget?
    @State private var activeBottomSheet: ShellPresentedModal? = nil
    @State private var activeFullScreenModal: ShellPresentedModal? = nil
    @State private var queuedModals: [ShellPresentedModal] = []

    @State private var isBriefingRailVisible: Bool = true
    @State private var compactingScopeKey: String? = nil
    @State private var forkingScopeKey: String? = nil
    @State private var measuredHeaderHeight: CGFloat = OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2

    private static var defaultHeaderHeight: CGFloat {
        OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2
    }

    private var appearanceMode: OrbitAppearanceMode {
        OrbitAppearanceMode.fromStorage(appearanceRaw)
    }

    private var activeScopeKey: String? {
        guard let hid = store.activeHost?.hostId ?? store.selectedHostId, !hid.isEmpty,
              let aid = store.isDraftNewSession ? nil : store.activeAgent?.agentId, !aid.isEmpty else {
            return nil
        }
        return "\(hid)::\(aid)"
    }

    var body: some View {
        let bottomSheetId = presentedModal?.isFullScreenCover == false ? presentedModal?.presentationId : nil
        let fullScreenId = presentedModal?.isFullScreenCover == true ? presentedModal?.presentationId : nil

        GeometryReader { geo in
            let fullWidth = unshrunkViewportSize.width > 0 ? unshrunkViewportSize.width : geo.size.width
            let fullHeight = unshrunkViewportSize.height > 0 ? unshrunkViewportSize.height : geo.size.height
            let fullRegions = unshrunkViewportSize.width > 0
                ? unshrunkReservedRegions
                : OrbitFoldGeometryAdapter.extractReservedRegions(from: geo, injected: injectedReservedRegions)
            let width = fullWidth
            let viewportGeometry = OrbitFoldGeometryAdapter.makeViewportGeometry(
                size: CGSize(width: fullWidth, height: fullHeight),
                reservedRegions: fullRegions,
                horizontalSizeClass: horizontalSizeClass,
                verticalSizeClass: verticalSizeClass,
                keyboardHeight: keyboardObserver.keyboardHeight,
                isSoftwareKeyboardVisible: keyboardObserver.isSoftwareKeyboardVisible
            )
            let viewportLayout = OrbitViewportLayoutClassifier.classify(viewportGeometry)
            let isSplitLayout = viewportLayout.supportsPersistentSidebar
            let isPersistentSidebarVisible = isSplitLayout && !store.isPadSidebarCollapsed
            let isWideBriefingLayout = viewportLayout.layoutClass == .expanded && width >= 1024
            let sidebarOccupied: CGFloat = isPersistentSidebarVisible
                ? CGFloat(viewportLayout.preferredSidebarWidth)
                : 0
            let canShowInlineInspector = viewportLayout.supportsInlineInspector
                && (viewportLayout.layoutClass == .duoBook || width >= 1024 || (width - sidebarOccupied) >= 620)
            let headerHeight = max(Self.defaultHeaderHeight, measuredHeaderHeight)
            let headerLeadOcclusion = CGFloat(viewportLayout.headerLeadingOcclusionInset)
            let headerTrailOcclusion = CGFloat(viewportLayout.headerTrailingOcclusionInset)

            ZStack(alignment: .top) {
                unifiedWorkspaceShell(
                    availableWidth: width,
                    topSafeAreaInset: geo.safeAreaInsets.top,
                    viewportLayout: viewportLayout,
                    isSplitLayout: isSplitLayout,
                    canShowInlineInspector: canShowInlineInspector,
                    isWideBriefingLayout: isWideBriefingLayout
                )

                ShellToastAndErrorOverlay(
                    store: store,
                    isVisible: !store.isDrawerOpen,
                    headerHeight: headerHeight,
                    leadingOcclusionInset: headerLeadOcclusion,
                    trailingOcclusionInset: headerTrailOcclusion
                )
            }
            .overlay {
                ZStack {
                    if let undo = store.pendingArchiveUndo {
                        ArchiveUndoPlacement(
                            viewportHeight: geo.size.height,
                            headerHeight: headerHeight
                        ) {
                            bottomArchiveUndoOverlay(undo)
                        }
                        .transition(.opacity)
                    }
                }
                .animation(
                    OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                    value: store.pendingArchiveUndo != nil
                )
            }
            .environment(\.orbitStageDockMetrics, primaryStageDockMetrics)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                keyboardObserver.start()
                store.updateViewportGeometry(viewportGeometry)
                if isPersistentSidebarVisible && store.isDrawerOpen {
                    store.isDrawerOpen = false
                }
                syncIncomingStoreSheet()
                syncIncomingSubagentInspector(store.subagentInspectorTarget)
                syncShellModalPresentationFlag()
            }
            .onChange(of: viewportGeometry) { _, nextGeometry in
                store.updateViewportGeometry(nextGeometry)
            }
            .onChange(of: isPersistentSidebarVisible) { _, persistent in
                if persistent && store.isDrawerOpen {
                    store.isDrawerOpen = false
                }
            }
            .onDisappear {
                keyboardObserver.stop()
                if store.isShellModalPresented {
                    store.isShellModalPresented = false
                }
            }
        }
        .background {
            // Measure full unshrunk viewport size & foldable reserved regions independent of software
            // keyboard avoidance so raising the keyboard on iPad landscape (1194x834) or Duo landscape
            // (890x626) NEVER drops height < 540pt, collapses the sidebar, or causes Sheet<->Inline ping-pong.
            GeometryReader { fullGeo in
                let measuredRegions = OrbitFoldGeometryAdapter.extractReservedRegions(
                    from: fullGeo,
                    injected: injectedReservedRegions
                )
                Color.clear
                    .onAppear {
                        unshrunkViewportSize = fullGeo.size
                        unshrunkReservedRegions = measuredRegions
                    }
                    .onChange(of: fullGeo.size) { _, nextSize in
                        if abs(unshrunkViewportSize.width - nextSize.width) > 0.5
                            || abs(unshrunkViewportSize.height - nextSize.height) > 0.5 {
                            unshrunkViewportSize = nextSize
                        }
                        unshrunkReservedRegions = OrbitFoldGeometryAdapter.extractReservedRegions(
                            from: fullGeo,
                            injected: injectedReservedRegions
                        )
                    }
                    .onChange(of: measuredRegions) { _, nextRegions in
                        if unshrunkReservedRegions != nextRegions {
                            unshrunkReservedRegions = nextRegions
                        }
                    }
            }
            .ignoresSafeArea(.keyboard)
            .allowsHitTesting(false)
        }
        .background(palette.canvas.ignoresSafeArea())
        .onChange(of: storeSheetRequest) { _ in
            syncIncomingStoreSheet()
        }
        .onChange(of: store.subagentInspectorTarget) { _ in
            syncIncomingSubagentInspector(store.subagentInspectorTarget)
        }
        .sheet(item: modalBinding(isFullScreen: false, presentationId: bottomSheetId), onDismiss: {
            handleModalDismissed(closedPresentationId: bottomSheetId)
        }) { modal in
            modalContent(for: modal)
                .environment(\.orbitPalette, palette)
                .preferredColorScheme(appearanceMode.preferredColorScheme)
                .presentationDetents(modal.presentationDetents)
                .presentationDragIndicator(.visible)
                .onAppear { modalDidAppear(modal) }
        }
        .fullScreenCover(item: modalBinding(isFullScreen: true, presentationId: fullScreenId), onDismiss: {
            handleModalDismissed(closedPresentationId: fullScreenId)
        }) { modal in
            modalContent(for: modal)
                .environment(\.orbitPalette, palette)
                .preferredColorScheme(appearanceMode.preferredColorScheme)
                .onAppear { modalDidAppear(modal) }
        }
        .modifier(renameAlert(isEnabled: presentedModal == nil && queuedModals.isEmpty))
    }

    // MARK: - Serialized Single-Modal Router (H-34, H-36, H-48, H-51)

    private func allocatePresentationId() -> UInt64 {
        let id = nextPresentationId
        nextPresentationId &+= 1
        return id
    }

    private var storeSheetRequest: ShellStoreSheetRequest {
        ShellStoreSheetRequest(destination: store.activeSheet, pending: store.pendingSheetDestinations)
    }

    private func syncShellModalPresentationFlag() {
        let presented = presentedModal != nil || !queuedModals.isEmpty
        if store.isShellModalPresented != presented {
            store.isShellModalPresented = presented
        }
    }

    private func modalBinding(isFullScreen: Bool, presentationId: UInt64?) -> Binding<ShellPresentedModal?> {
        Binding(
            get: { isFullScreen ? activeFullScreenModal : activeBottomSheet },
            set: { modal in
                guard modal == nil, let presentationId, presentedModal?.presentationId == presentationId else { return }
                dismissingPresentationId = presentationId
                if let presentedModal { clearPresentationBinding(for: presentedModal) }
            }
        )
    }

    private func modalDidAppear(_ modal: ShellPresentedModal) {
        guard presentedModal?.presentationId == modal.presentationId else { return }
        appearedPresentationId = modal.presentationId
        if dismissingPresentationId == modal.presentationId {
            DispatchQueue.main.async {
                guard dismissingPresentationId == modal.presentationId else { return }
                clearPresentationBinding(for: modal)
            }
        }
    }

    private func beginDismissal() {
        guard dismissingPresentationId == nil, let modal = presentedModal else { return }
        dismissingPresentationId = modal.presentationId
        // If SwiftUI has not mounted the presentation yet, clearing the item now can
        // prevent both the presentation and its onDismiss callback.
        if appearedPresentationId == modal.presentationId {
            clearPresentationBinding(for: modal)
        }
    }

    private func clearPresentationBinding(for modal: ShellPresentedModal) {
        if modal.isFullScreenCover {
            activeFullScreenModal = nil
        } else {
            activeBottomSheet = nil
        }
    }

    private func routeModal(_ modal: ShellPresentedModal) {
        if presentedModal == nil && dismissingPresentationId == nil {
            presentImmediately(modal)
        } else {
            let next = OrbitModalQueueLogic.enqueue(
                modal, into: queuedModals, currentlyPresented: presentedModal,
                isDismissing: dismissingPresentationId != nil
            )
            guard next.count != queuedModals.count else { return }
            queuedModals = next
            beginDismissal()
            syncShellModalPresentationFlag()
        }
    }

    private func presentImmediately(_ modal: ShellPresentedModal) {
        presentedModal = modal
        if modal.isFullScreenCover {
            activeFullScreenModal = modal
        } else {
            activeBottomSheet = modal
        }
        syncShellModalPresentationFlag()
        switch modal {
        case let .destination(dest, _):
            reassertDestinationScope(dest)
            if store.activeSheet != dest {
                store.activeSheet = dest
            }
            if store.subagentInspectorTarget != nil {
                store.subagentInspectorTarget = nil
            }
        case let .subagentInspector(target, _):
            if store.subagentInspectorTarget != target {
                store.subagentInspectorTarget = target
            }
            if store.activeSheet != nil {
                store.activeSheet = nil
            }
        case .workspaceScripts, .worktreeHandoff, .contextOccupancy:
            if store.activeSheet != nil {
                store.activeSheet = nil
            }
            if store.subagentInspectorTarget != nil {
                store.subagentInspectorTarget = nil
            }
        }
        lastStoreSheetRequest = storeSheetRequest
        lastSubagentInspectorTarget = store.subagentInspectorTarget
    }

    private func syncIncomingStoreSheet() {
        let request = storeSheetRequest
        guard request != lastStoreSheetRequest else { return }
        let previousDestination = lastStoreSheetRequest.destination
        let pending = store.takePendingSheetDestinations()
        lastStoreSheetRequest = ShellStoreSheetRequest(destination: request.destination, pending: [])
        if request.destination != previousDestination {
            if let destination = request.destination {
                routeModal(.destination(destination, presentationId: allocatePresentationId()))
            } else {
                if presentedModal?.storeDestination != nil { beginDismissal() }
                queuedModals.removeAll { $0.storeDestination != nil }
                syncShellModalPresentationFlag()
            }
        }
        for destination in pending {
            routeModal(.destination(destination, presentationId: allocatePresentationId()))
        }
    }

    private func syncIncomingSubagentInspector(_ target: OrbitSubagentInspectorTarget?) {
        guard target != lastSubagentInspectorTarget else { return }
        if let target, store.canShowInlineDiffInspector {
            // On unfolded iPhone Duo Book & expanded iPad, promote subagent inspection directly
            // into the inline side-by-side inspector pane instead of covering Stage with a sheet.
            lastSubagentInspectorTarget = nil
            store.subagentInspectorTarget = nil
            if presentedModal?.subagentInspectorTarget != nil { beginDismissal() }
            queuedModals.removeAll { $0.subagentInspectorTarget != nil }
            syncShellModalPresentationFlag()
            store.promoteSubagentToInlineInspector(target)
            return
        }
        lastSubagentInspectorTarget = target
        if let target {
            routeModal(.subagentInspector(target, presentationId: allocatePresentationId()))
        } else {
            if presentedModal?.subagentInspectorTarget != nil { beginDismissal() }
            queuedModals.removeAll { $0.subagentInspectorTarget != nil }
            syncShellModalPresentationFlag()
        }
    }

    private func handleModalDismissed(closedPresentationId: UInt64?) {
        guard let closedPresentationId, let closed = presentedModal,
              closed.presentationId == closedPresentationId else { return }
        dismissingPresentationId = closedPresentationId
        clearPresentationBinding(for: closed)

        DispatchQueue.main.async {
            guard dismissingPresentationId == closedPresentationId else { return }
            // A request can reach the Store before SwiftUI delivers its onChange.
            syncIncomingStoreSheet()
            syncIncomingSubagentInspector(store.subagentInspectorTarget)

            let (next, remaining) = OrbitModalQueueLogic.dequeue(from: queuedModals)
            queuedModals = remaining
            presentedModal = nil
            appearedPresentationId = nil
            dismissingPresentationId = nil
            if let next {
                presentImmediately(next)
            } else {
                if let destination = closed.storeDestination, store.activeSheet == destination {
                    store.activeSheet = nil
                }
                if let target = closed.subagentInspectorTarget, store.subagentInspectorTarget == target {
                    store.subagentInspectorTarget = nil
                }
                lastStoreSheetRequest = storeSheetRequest
                lastSubagentInspectorTarget = store.subagentInspectorTarget
                syncShellModalPresentationFlag()
            }
        }
    }

    private func presentWorkspaceScripts(hostId: String, workspaceId: String, title: String) {
        OrbitHaptics.trigger(.selection)
        let pid = allocatePresentationId()
        routeModal(.workspaceScripts(
            hostId: hostId,
            workspaceId: workspaceId,
            title: title,
            presentationId: pid
        ))
    }

    private func presentWorktreeHandoff(hostId: String?, workspaceId: String) {
        OrbitHaptics.trigger(.selection)
        let pid = allocatePresentationId()
        routeModal(.worktreeHandoff(
            hostId: hostId,
            workspaceId: workspaceId,
            presentationId: pid
        ))
    }

    private func presentContextOccupancy() {
        OrbitHaptics.trigger(.selection)
        store.refreshContextOccupancy(force: false)
        let pid = allocatePresentationId()
        routeModal(.contextOccupancy(presentationId: pid))
    }

    private func dismissAllFirstResponders() {
        store.composerState.requestBlur()
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    private func compactActiveAgentContext(hostId: String, agentId: String) {
        guard !hostId.isEmpty, !agentId.isEmpty else { return }
        let scopeKey = "\(hostId)::\(agentId)"
        guard compactingScopeKey != scopeKey else { return }
        compactingScopeKey = scopeKey
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            defer {
                if compactingScopeKey == scopeKey {
                    compactingScopeKey = nil
                }
            }
            let outcome = await store.compactAgentContextScoped(hostId: hostId, agentId: agentId)
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Compacting context…"))
                store.reloadAgentStage(hostId: hostId, agentId: agentId)
                if store.selectedHostId == hostId && store.selectedAgentId == agentId {
                    store.refreshContextOccupancy(force: true)
                }
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    private func forkActiveConversation(hostId: String, agentId: String, worktree: Bool) {
        guard !hostId.isEmpty, !agentId.isEmpty else { return }
        let scopeKey = "\(hostId)::\(agentId)"
        guard forkingScopeKey != scopeKey else { return }
        forkingScopeKey = scopeKey
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            defer {
                if forkingScopeKey == scopeKey {
                    forkingScopeKey = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.forkAgentRequest(
                    req: FfiForkAgentRequest(
                        hostId: hid,
                        sourceAgentId: agentId,
                        upToSeq: nil,
                        worktree: worktree,
                        branch: nil,
                        baseRef: nil,
                        title: nil,
                        initialPrompt: nil
                    )
                )
            }
            switch outcome {
            case let .success(result):
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(hostId)
                store.selectAgent(hostId: hostId, agentId: result.agent.agentId)
                store.markAgentReadOnCore(hostId: hostId, agentId: result.agent.agentId)
                store.showToast(
                    worktree
                        ? OrbitL10n.tr("Forked in worktree")
                        : OrbitL10n.tr("Forked conversation")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    private func renameAlert(isEnabled: Bool) -> OrbitRenameAlertModifier {
        OrbitRenameAlertModifier(store: store, isEnabled: isEnabled, onCommit: commitRename)
    }

    private func commitRename(target: OrbitRenameTarget, primaryField: String, secondaryField: String) {
        let title = primaryField.trimmingCharacters(in: .whitespacesAndNewlines)
        switch target {
        case let .agent(hid, aid, _, _):
            let handle = secondaryField
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            store.updateAgentIdentity(
                hostId: hid,
                agentId: aid,
                handle: handle.isEmpty ? nil : handle,
                title: title.isEmpty ? nil : title,
                lockHandle: !handle.isEmpty,
                lockTitle: !title.isEmpty
            )
        case let .workspace(hid, wid, _):
            if !title.isEmpty {
                Task { @MainActor in
                    let outcome = await store.renameWorkspaceConfirmed(
                        hostId: hid,
                        workspaceId: wid,
                        title: title
                    )
                    switch outcome {
                    case .success:
                        OrbitHaptics.trigger(.success)
                        store.reloadHostDetail(hid)
                        store.showToast(OrbitL10n.fmt("Renamed workspace to %@", title))
                    case .stale:
                        break
                    case let .failure(message):
                        OrbitHaptics.trigger(.warning)
                        store.showToast(message, isWarning: true)
                    }
                }
            }
        case let .project(hid, pid, _):
            if !title.isEmpty {
                store.renameProject(projectId: pid, newName: title, hostId: hid)
            }
        }
    }

    // MARK: - Unified Split & Compact Drawer Shell (Stable Stage Identity Across iPad Resize)

    private func unifiedWorkspaceShell(
        availableWidth: CGFloat,
        topSafeAreaInset: CGFloat,
        viewportLayout: OrbitResolvedViewportLayout,
        isSplitLayout: Bool,
        canShowInlineInspector: Bool,
        isWideBriefingLayout: Bool
    ) -> some View {
        // Reserve at least 56pt exposed scrim even on 320pt iPad Slide Over (>= 44pt HIG target).
        let preferredDrawerWidth = CGFloat(viewportLayout.preferredSidebarWidth)
        let maxSlideOverSafeWidth = max(248, availableWidth - 56)
        let drawerWidth = min(340, min(maxSlideOverSafeWidth, max(272, preferredDrawerWidth)))
        let isPersistentSidebarVisible = isSplitLayout && !store.isPadSidebarCollapsed
        let sidebarWidth = CGFloat(viewportLayout.preferredSidebarWidth)
        let sidebarOccupied: CGFloat = isPersistentSidebarVisible ? sidebarWidth : 0
        let allowOverlayDrawer = OrbitViewportLayoutClassifier.shouldAllowDrawerOpenPan(
            isSidebarVisible: isPersistentSidebarVisible
        )
        let isInspectorOpen = canShowInlineInspector
            && (store.isPadDiffInspectorVisible || store.inlineSubagentInspectorTarget != nil)
        let requireSafeEdgeForDrawer = isInspectorOpen || viewportLayout.isSplitCapable
        let verticalHingeClearance = CGFloat(viewportLayout.verticalHingeClearance)
        let maxInspectorWidth = max(260, availableWidth - sidebarOccupied - verticalHingeClearance - 280)
        let inspectorWidth = min(
            max(260, CGFloat(viewportLayout.preferredInlineInspectorWidth)),
            maxInspectorWidth
        )
        let showPersistentBriefingRail = isSplitLayout
            && isWideBriefingLayout
            && store.isActiveAgentPersonalAgent
            && !store.hosts.isEmpty
            && !store.isShowingGlobalOverview
            && !store.isShowingPersonalAgentSetup
            && !isInspectorOpen
            && isBriefingRailVisible
        let scopeKey = activeScopeKey
        let isCompacting = scopeKey != nil && compactingScopeKey == scopeKey
        let isForking = scopeKey != nil && forkingScopeKey == scopeKey

        return CompactDrawerTransition(
            isEnabled: allowOverlayDrawer,
            requireSafeEdgeForOpen: requireSafeEdgeForDrawer,
            isModalPresented: store.isShellModalPresented,
            canWarmMountDrawer: store.hasCompletedInitialFleetLoad,
            isOpen: $store.isDrawerOpen,
            drawerWidth: drawerWidth,
            reduceMotion: reduceMotion,
            onDismissKeyboard: dismissAllFirstResponders
        ) {
            HStack(spacing: 0) {
                if isPersistentSidebarVisible {
                    FleetDrawerView(store: store, isCompactOverlay: false)
                        .equatable()
                        .frame(width: sidebarWidth)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    OrbitHairline(axis: .vertical)
                }

                WorkspaceStagePane(
                    store: store,
                    showSidebarButton: true,
                    isSidebarVisible: isPersistentSidebarVisible || store.isDrawerOpen,
                    isSplitLayout: isSplitLayout,
                    canShowInlineInspector: canShowInlineInspector,
                    isWideBriefingLayout: isWideBriefingLayout,
                    isBriefingRailVisible: showPersistentBriefingRail,
                    topSafeAreaInset: topSafeAreaInset,
                    headerLeadingOcclusionInset: isPersistentSidebarVisible ? 0 : CGFloat(viewportLayout.headerLeadingOcclusionInset),
                    headerTrailingOcclusionInset: (isInspectorOpen || showPersistentBriefingRail) ? 0 : CGFloat(viewportLayout.headerTrailingOcclusionInset),
                    isCompactingContext: isCompacting,
                    isForkingConversation: isForking,
                    onToggleSidebar: {
                        OrbitHaptics.trigger(.selection)
                        if isSplitLayout {
                            if store.isDrawerOpen {
                                OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                                    store.isDrawerOpen = false
                                }
                            } else {
                                OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                                    store.togglePadSidebarCollapsed()
                                }
                            }
                        } else {
                            dismissAllFirstResponders()
                            OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                                store.isDrawerOpen.toggle()
                            }
                        }
                    },
                    onToggleBriefingRail: {
                        guard isSplitLayout else { return }
                        OrbitHaptics.trigger(.selection)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                            if store.isPadDiffInspectorVisible || store.inlineSubagentInspectorTarget != nil {
                                store.closeInlineInspector()
                                isBriefingRailVisible = true
                            } else {
                                isBriefingRailVisible.toggle()
                            }
                        }
                    },
                    onOpenWorkspaceScripts: presentWorkspaceScripts,
                    onOpenWorktreeHandoff: presentWorktreeHandoff,
                    onOpenContextOccupancy: presentContextOccupancy,
                    onForkConversation: forkActiveConversation,
                    onCompactContext: compactActiveAgentContext,
                    onHeaderHeightChange: { nextHeight in
                        let clamped = max(Self.defaultHeaderHeight, nextHeight)
                        if abs(clamped - measuredHeaderHeight) > 0.5 {
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) { measuredHeaderHeight = clamped }
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvas.ignoresSafeArea())

                if isInspectorOpen {
                    if verticalHingeClearance > 0 {
                        ZStack {
                            palette.canvas.ignoresSafeArea()
                            OrbitHairline(axis: .vertical)
                        }
                        .frame(width: verticalHingeClearance)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    } else {
                        OrbitHairline(axis: .vertical)
                    }
                    PadMultiTabInspectorView(
                        store: store,
                        trailingOcclusionInset: CGFloat(viewportLayout.headerTrailingOcclusionInset)
                    )
                    .frame(width: inspectorWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if showPersistentBriefingRail {
                    OrbitHairline(axis: .vertical)
                    PersonalAgentBriefingRailView(
                        store: store,
                        onClose: {
                            OrbitHaptics.trigger(.selection)
                            OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                                isBriefingRailVisible = false
                            }
                        }
                    )
                    .frame(width: OrbitSpacing.briefingRailWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } drawer: {
            FleetDrawerView(store: store, isCompactOverlay: true)
                .equatable()
                .frame(width: drawerWidth)
                .frame(maxHeight: .infinity)
                .background(palette.drawer.ignoresSafeArea())
                .overlay(alignment: .trailing) {
                    OrbitHairline(axis: .vertical)
                        .ignoresSafeArea()
                }
        }
    }

    // MARK: - Modal Routing

    @ViewBuilder
    private func modalContent(for modal: ShellPresentedModal) -> some View {
        switch modal {
        case let .destination(destination, _):
            sheetContent(for: destination)
        case let .workspaceScripts(hostId, workspaceId, title, _):
            WorkspaceScriptsSheet(
                store: store,
                hostId: hostId,
                workspaceId: workspaceId,
                workspaceTitle: title
            )
        case let .worktreeHandoff(hostId, workspaceId, _):
            WorktreeHandoffSheet(store: store, workspaceId: workspaceId, hostId: hostId)
        case .contextOccupancy:
            ContextOccupancyDetailSheet(store: store)
                .tint(palette.primary)
        case let .subagentInspector(target, _):
            SubagentInspectorSheet(store: store, target: target)
        }
    }

    private func reassertDestinationScope(_ destination: OrbitSheetDestination) {
        switch destination {
        case let .gitDiff(hostId, rootCwd), let .pty(hostId, rootCwd),
             let .workspaceFiles(_, hostId, rootCwd):
            store.reassertSheetScope(hostId: hostId, rootCwd: rootCwd)
        default:
            break
        }
    }

    @ViewBuilder
    private func sheetContent(for destination: OrbitSheetDestination) -> some View {
        switch destination {
        case let .gitDiff(hostId, rootCwd):
            GitDiffSheet(store: store, targetHostId: hostId, targetRootCwd: rootCwd)
        case let .pty(hostId, rootCwd):
            NativePtySheet(store: store, targetHostId: hostId, targetRootCwd: rootCwd)
        case .qrPair:
            QrPairSheet(store: store)
        case .directoryBrowser:
            DirectoryBrowserSheet(store: store)
        case .settings:
            SettingsAndQuotasSheet(store: store, appearanceRaw: $appearanceRaw)
        case let .workspaceBoard(workspaceId, hostId):
            WorkspaceBoardSheet(store: store, workspaceId: workspaceId, hostId: hostId)
        case let .workspaceSessionDirectory(hostId, workspaceId):
            WorkspaceSessionDirectorySheet(store: store, hostId: hostId, workspaceId: workspaceId)
        case .sessionOverview:
            SessionOverviewSheet(store: store)
                .modifier(renameAlert(isEnabled: true))
        case .sideQuestion:
            SideQuestionSheet(store: store)
        case let .workspaceFiles(initialPath, hostId, rootCwd):
            WorkspaceFilesSheet(store: store, initialPath: initialPath, targetHostId: hostId, targetRootCwd: rootCwd)
        case .automations:
            AutomationsSheet(store: store)
        case .archivedThreads:
            ArchivedThreadsSheet(store: store)
        case let .spawnPeer(workspaceId, hostId):
            SpawnPeerSheet(store: store, workspaceId: workspaceId, hostId: hostId)
        case let .createWorkspace(hostId, projectRoot, projectName, isGitRepo, moveAgentId):
            CreateWorkspaceSheet(
                store: store,
                hostId: hostId,
                projectRoot: projectRoot,
                projectName: projectName,
                isGitRepo: isGitRepo,
                moveAgentId: moveAgentId
            )
        case let .worktreeHandoff(hostId, workspaceId):
            WorktreeHandoffSheet(store: store, workspaceId: workspaceId, hostId: hostId ?? store.selectedHostId)
        case .globalSearch:
            GlobalSearchSheet(store: store)
        case .personalRouter:
            PersonalRouterAndMeshSheet(store: store)
        case .personalAgentBriefing:
            PersonalAgentBriefingRailView(
                store: store,
                dismissOnNavigate: true,
                onClose: { store.activeSheet = nil }
            )
            .background(palette.canvas.ignoresSafeArea())
        case .transcriptExport:
            TranscriptExportSheet(store: store)
        case .subagentsList:
            SubagentsListSheet(store: store)
        }
    }

    // MARK: - Archive Undo (Bottom Non-Blocking)

    private func bottomArchiveUndoOverlay(_ undo: OrbitPendingArchiveUndo) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: "archivebox")
                .font(OrbitTypography.iconSmall)
                .foregroundStyle(palette.fgSecondary)
            Text(OrbitL10n.fmt("Archived \"%@\"", undo.title))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
            Button(OrbitL10n.tr("Undo")) {
                store.undoPendingArchive()
            }
            .font(OrbitTypography.subhead(.semibold))
            .foregroundStyle(palette.primary)
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: 36)
            .contentShape(Rectangle())
            Button {
                store.dismissArchiveUndo()
            } label: {
                Image(systemName: "xmark")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Dismiss"))
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.xs)
        .orbitGlassSurface(
            in: Capsule(),
            fallbackFill: palette.elevated,
            fallbackBorder: palette.hairline,
            fallbackShadowOpacity: 0.14
        )
    }
}

private struct ShellToastAndErrorOverlay: View {
    @ObservedObject var store: OrbitIosStore
    let isVisible: Bool
    let headerHeight: CGFloat
    var leadingOcclusionInset: CGFloat = 0
    var trailingOcclusionInset: CGFloat = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitStageDockMetrics) private var dockMetrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let topInset: CGFloat = headerHeight + (dockMetrics?.topChromeHeight ?? 0) + OrbitSpacing.sm
        let showContent = isVisible && (store.toastMessage != nil || store.lastError != nil)

        VStack(spacing: OrbitSpacing.sm) {
            if isVisible, let message = store.toastMessage {
                HStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: store.toastIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(store.toastIsWarning ? palette.warning : palette.direct)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.sm)
                .orbitGlassSurface(
                    in: Capsule(),
                    fallbackFill: palette.elevated,
                    fallbackBorder: palette.hairline,
                    fallbackShadowOpacity: 0.12
                )
                .padding(.leading, OrbitSpacing.lg + leadingOcclusionInset)
                .padding(.trailing, OrbitSpacing.lg + trailingOcclusionInset)
                .allowsHitTesting(false)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }

            if isVisible, let err = store.lastError {
                HStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.danger)
                    Text(err)
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                    if store.core == nil {
                        Button(OrbitL10n.tr("Reset")) {
                            store.resetLocalVaultAndReinitialize()
                        }
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                    }
                    Button {
                        store.clearError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Dismiss Error"))
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.sm)
                .orbitGlassSurface(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: palette.danger.opacity(0.12),
                    fallbackFill: palette.elevated,
                    fallbackBorder: palette.danger.opacity(0.35),
                    fallbackShadowOpacity: 0.10
                )
                .padding(.leading, OrbitSpacing.lg + leadingOcclusionInset)
                .padding(.trailing, OrbitSpacing.lg + trailingOcclusionInset)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.top, showContent ? topInset : 0)
        .animation(
            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
            value: store.toastMessage
        )
        .animation(
            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
            value: store.lastError
        )
    }
}

// MARK: - Shared Workspace Header Context, Title Trigger & Menus (Mobile Header v2)

fileprivate enum HeaderTruncation: Equatable {
    case tail
    case middle

    var swiftUI: Text.TruncationMode {
        switch self {
        case .tail: return .tail
        case .middle: return .middle
        }
    }
}

fileprivate struct HeaderSubtitleParts: Equatable {
    let leading: String
    let separator: String?
    let trailing: String?
    let leadingTruncation: HeaderTruncation
    let trailingTruncation: HeaderTruncation
    let leadingPriority: Double
    let trailingPriority: Double

    static let empty = HeaderSubtitleParts(
        leading: "",
        separator: nil,
        trailing: nil,
        leadingTruncation: .tail,
        trailingTruncation: .tail,
        leadingPriority: 0,
        trailingPriority: 0
    )

    static func single(_ text: String, truncation: HeaderTruncation = .tail) -> HeaderSubtitleParts {
        HeaderSubtitleParts(
            leading: text,
            separator: nil,
            trailing: nil,
            leadingTruncation: truncation,
            trailingTruncation: .tail,
            leadingPriority: 0,
            trailingPriority: 0
        )
    }

    static func pair(
        leading: String,
        separator: String,
        trailing: String,
        leadingTruncation: HeaderTruncation,
        trailingTruncation: HeaderTruncation,
        leadingPriority: Double,
        trailingPriority: Double
    ) -> HeaderSubtitleParts {
        let cleanLeading = leading.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTrailing = trailing.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanLeading.isEmpty {
            return .single(cleanTrailing, truncation: trailingTruncation)
        }
        if cleanTrailing.isEmpty {
            return .single(cleanLeading, truncation: leadingTruncation)
        }
        return HeaderSubtitleParts(
            leading: cleanLeading,
            separator: separator,
            trailing: cleanTrailing,
            leadingTruncation: leadingTruncation,
            trailingTruncation: trailingTruncation,
            leadingPriority: leadingPriority,
            trailingPriority: trailingPriority
        )
    }

    var isEmpty: Bool {
        leading.isEmpty && (trailing?.isEmpty ?? true)
    }

    var plainText: String {
        guard let trailing, !trailing.isEmpty else { return leading }
        guard let separator, !separator.isEmpty else { return "\(leading) \(trailing)" }
        return "\(leading) \(separator) \(trailing)"
    }
}

@MainActor
fileprivate struct WorkspaceHeaderContext {
    let store: OrbitIosStore
    let canShowInlineInspector: Bool

    let activeHost: FfiHostCard?
    let activeAgent: FfiAgentCard?
    let scopedHostId: String?
    let parentHostId: String?
    let parentAgentId: String?
    let parentAgentTitle: String?
    let isConnectionHealthy: Bool
    let isConnecting: Bool
    let isWorktree: Bool
    let resolvedGitBranch: String
    let compactHostLabel: String
    let model: OrbitHeaderDisplayModel
    let primaryTitle: String
    let subtitleParts: HeaderSubtitleParts
    let renderedSubtitleText: String
    let transportHeaderSummary: String?

    init(store: OrbitIosStore, canShowInlineInspector: Bool) {
        self.store = store
        self.canShowInlineInspector = canShowInlineInspector

        let activeHost = store.activeHost
        let activeAgent = store.isDraftNewSession ? nil : store.activeAgent
        self.activeHost = activeHost
        self.activeAgent = activeAgent
        self.scopedHostId = activeHost?.hostId ?? store.selectedHostId

        let parentAgentId: String? = {
            guard let agent = activeAgent, let pid = agent.parentAgentId, !pid.isEmpty else { return nil }
            return pid
        }()
        let parentHostId: String? = {
            guard let agent = activeAgent, parentAgentId != nil else { return nil }
            let trimmed = agent.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? store.selectedHostId : trimmed
        }()
        let parentAgentTitle: String? = {
            guard let pid = parentAgentId else { return nil }
            let phid = parentHostId ?? store.selectedHostId
            let title = store.detail(forHostId: phid)?.agents.first(where: { $0.agentId == pid })?.title
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? OrbitL10n.tr("Parent Session") : title
        }()
        self.parentAgentId = parentAgentId
        self.parentHostId = parentHostId
        self.parentAgentTitle = parentAgentTitle

        let isConnectionHealthy: Bool = {
            guard let host = activeHost else { return false }
            switch host.connectionState {
            case .onlineDirect, .onlineRelay:
                return true
            case .connectingDirect, .connectingRelay, .disconnected:
                return false
            }
        }()
        let isConnecting: Bool = {
            guard let host = activeHost else { return false }
            switch host.connectionState {
            case .connectingDirect, .connectingRelay:
                return true
            case .onlineDirect, .onlineRelay, .disconnected:
                return false
            }
        }()
        self.isConnectionHealthy = isConnectionHealthy
        self.isConnecting = isConnecting

        let isWorktree: Bool = {
            if let branch = activeAgent?.worktreeBranch,
               !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return store.activeWorkspace?.isWorktree == true
        }()
        let resolvedGitBranch: String = {
            if let wb = activeAgent?.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !wb.isEmpty {
                return wb
            }
            if let wsBranch = store.activeWorkspace?.gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !wsBranch.isEmpty {
                return wsBranch
            }
            return store.activeGitBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }()
        self.isWorktree = isWorktree
        self.resolvedGitBranch = resolvedGitBranch

        let compactHostLabel: String = {
            guard let host = activeHost else { return "" }
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }()
        self.compactHostLabel = compactHostLabel

        let model = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: !store.hosts.isEmpty,
            isShowingGlobalOverview: store.isShowingGlobalOverview,
            isShowingPaSetup: store.isShowingPersonalAgentSetup,
            isPersonalAgentSession: activeAgent?.isPersonalRouter == true,
            isDraft: !store.hosts.isEmpty && !store.isShowingGlobalOverview && !store.isShowingPersonalAgentSetup && activeAgent == nil,
            isNetworkOffline: store.isNetworkOffline,
            agentTitle: activeAgent?.title ?? "",
            parentAgentTitle: parentAgentTitle,
            activeCwd: store.activeCwd,
            hostName: compactHostLabel,
            hostCount: store.hosts.count,
            isConnectionHealthy: isConnectionHealthy,
            isConnecting: isConnecting,
            gitBranch: resolvedGitBranch,
            isWorktree: isWorktree
        ))
        self.model = model

        switch model.titleKind {
        case .orbit:
            self.primaryTitle = "Orbit"
        case .overview:
            self.primaryTitle = OrbitL10n.tr("Overview")
        case .personalAgent:
            self.primaryTitle = OrbitL10n.tr("Personal Agent")
        case .newConversation:
            self.primaryTitle = OrbitL10n.tr("New Conversation")
        case .text:
            self.primaryTitle = model.titleText
        }

        let subtitleParts: HeaderSubtitleParts = {
            switch model.subtitleKind {
            case .none:
                return .empty
            case .hostsCount:
                let count = store.hosts.count
                return .single(OrbitL10n.fmt(count == 1 ? "%d host" : "%d hosts", count))
            case .networkOffline:
                return .single(OrbitL10n.tr("No Internet"))
            case .connecting:
                return .single(OrbitL10n.tr("Reconnecting…"))
            case .offline:
                return .single(OrbitL10n.tr("Offline · Tap to reconnect"))
            case .subagentParent:
                let parent = model.subtitlePrimary.isEmpty ? OrbitL10n.tr("Parent Session") : model.subtitlePrimary
                return .pair(
                    leading: OrbitL10n.tr("Subagent"),
                    separator: "·",
                    trailing: parent,
                    leadingTruncation: .tail,
                    trailingTruncation: .tail,
                    leadingPriority: 1,
                    trailingPriority: 0
                )
            case .worktreeBranch:
                return .single(model.subtitlePrimary, truncation: .middle)
            case .hostWorktree:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "·",
                    trailing: model.subtitleSecondary,
                    leadingTruncation: .middle,
                    trailingTruncation: .middle,
                    leadingPriority: 0,
                    trailingPriority: 1
                )
            case .hostRepo:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "/",
                    trailing: model.subtitleSecondary,
                    leadingTruncation: .middle,
                    trailingTruncation: .tail,
                    leadingPriority: 0,
                    trailingPriority: 1
                )
            case .repoBranch:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "·",
                    trailing: model.subtitleSecondary,
                    leadingTruncation: .tail,
                    trailingTruncation: .middle,
                    leadingPriority: 1,
                    trailingPriority: 0
                )
            case .repo:
                return .single(model.subtitlePrimary, truncation: .tail)
            case .hostSelectProject:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "·",
                    trailing: OrbitL10n.tr("Select folder"),
                    leadingTruncation: .middle,
                    trailingTruncation: .tail,
                    leadingPriority: 0,
                    trailingPriority: 1
                )
            case .selectProject:
                return .single(OrbitL10n.tr("Select folder"))
            }
        }()
        self.subtitleParts = subtitleParts
        self.renderedSubtitleText = subtitleParts.plainText

        if let host = activeHost {
            let route = OrbitFormatters.compactTopBarConnectionLabel(for: host)
            let routeSegment: String = {
                if let ping = host.lastPingMs, isConnectionHealthy {
                    return "\(route) (\(ping)ms)"
                }
                return route
            }()
            var segments = [compactHostLabel.isEmpty ? host.hostId : compactHostLabel, routeSegment]
            if !resolvedGitBranch.isEmpty {
                segments.append(resolvedGitBranch)
            }
            if !model.isCwdUnset {
                let compactCwd = OrbitFormatters.compactPath(store.activeCwd)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !compactCwd.isEmpty {
                    segments.append(compactCwd)
                }
            }
            self.transportHeaderSummary = segments.joined(separator: " · ")
        } else {
            self.transportHeaderSummary = nil
        }
    }

    var scopedContextOccupancy: FfiContextOccupancyBreakdown? {
        guard let agent = activeAgent,
              !agent.isPersonalRouter,
              let breakdown = store.activeContextOccupancy else {
            return nil
        }
        if !breakdown.agentId.isEmpty && breakdown.agentId != agent.agentId {
            return nil
        }
        return breakdown
    }

    var terminalCount: Int {
        store.currentHostDetail?.terminals.count ?? 0
    }

    var diffMenuSubtitle: String? {
        let totals = store.diffTotals
        guard totals.fileCount > 0 else { return nil }
        let fileLabel = totals.fileCount == 1
            ? OrbitL10n.fmt("%d file", totals.fileCount)
            : OrbitL10n.fmt("%d files", totals.fileCount)
        if totals.additions > 0 || totals.deletions > 0 {
            return "\(fileLabel) · +\(totals.additions) -\(totals.deletions)"
        }
        return fileLabel
    }

    var subagentCount: Int {
        store.visibleManagedSubagents.count + store.visibleProviderSubagents.count
    }

    var isPinned: Bool {
        guard let hid = scopedHostId, let aid = activeAgent?.agentId else { return false }
        return store.isThreadPinned(hostId: hid, agentId: aid)
    }

    func overviewDotColor(palette: OrbitPalette, isOverviewVisible: Bool = false) -> Color? {
        guard let agent = activeAgent, let hid = scopedHostId else { return nil }
        switch store.topBarOverviewBadgeTone(forAgent: agent, hostId: hid, isOverviewVisible: isOverviewVisible) {
        case .critical: return palette.warning
        case .accent: return palette.direct
        case .muted: return palette.accentSky
        case .none: return nil
        }
    }

    func overviewBadgeAccessibilityValue(isOverviewVisible: Bool = false) -> String {
        guard let agent = activeAgent, let hid = scopedHostId else { return "" }
        if isOverviewVisible { return "" }
        if agent.isPersonalRouter {
            let needsYou = Int(store.personalAgentBriefing?.counts.needsYou ?? store.totalPendingApprovals)
            if needsYou > 0 {
                return OrbitL10n.fmt(needsYou == 1 ? "%d pending approval" : "%d pending approvals", needsYou)
            }
            let running = Int(store.personalAgentBriefing?.counts.running ?? 0)
            if running > 0 {
                return OrbitL10n.tr("Active update")
            }
            return ""
        }
        switch store.topBarOverviewBadgeTone(forAgent: agent, hostId: hid, isOverviewVisible: false) {
        case .critical: return OrbitL10n.tr("Attention needed")
        case .accent: return OrbitL10n.tr("Active update")
        case .muted: return OrbitL10n.tr("Activity available")
        case .none: return ""
        }
    }

    func navigateBackToParent(hostId explicitHostId: String? = nil, agentId explicitAgentId: String? = nil) {
        guard let pid = explicitAgentId ?? parentAgentId, !pid.isEmpty else { return }
        let phid = explicitHostId ?? parentHostId
        OrbitHaptics.trigger(.selection)
        if let phid, !phid.isEmpty {
            store.selectAgent(hostId: phid, agentId: pid)
        } else {
            store.selectAgent(pid)
        }
    }
}

@MainActor
@ViewBuilder
private func workspaceHeaderFolderMenuButtons(
    store: OrbitIosStore,
    scopedHostId: String?,
    isCwdUnset: Bool
) -> some View {
    Button {
        store.hapticLight()
        store.openDirectoryBrowser(hostId: scopedHostId)
    } label: {
        Label(OrbitL10n.tr("Open Folder"), systemImage: "folder")
    }

    if !isCwdUnset {
        let cwdSnapshot = store.activeCwd
        Button {
            store.copyPathToClipboard(cwdSnapshot)
        } label: {
            Label(OrbitL10n.tr("Copy Path"), systemImage: "square.on.square")
        }
    }
}

@MainActor
@ViewBuilder
private func workspaceHeaderEnvironmentMenuItems(
    store: OrbitIosStore,
    canShowInlineInspector: Bool,
    ctx: WorkspaceHeaderContext,
    onOpenWorkspaceScripts: @escaping (String, String, String) -> Void,
    onOpenWorktreeHandoff: @escaping (String?, String) -> Void
) -> some View {
    let scopedHostId = ctx.scopedHostId

    // Native non-interactive Section header when host telemetry is present; headerless Section when nil (Parity-7).
    if let summary = ctx.transportHeaderSummary, !summary.isEmpty {
        Section {
            workspaceHeaderFolderMenuButtons(
                store: store,
                scopedHostId: scopedHostId,
                isCwdUnset: ctx.model.isCwdUnset
            )
        } header: {
            Text(summary)
        }
    } else {
        Section {
            workspaceHeaderFolderMenuButtons(
                store: store,
                scopedHostId: scopedHostId,
                isCwdUnset: ctx.model.isCwdUnset
            )
        }
    }

    Section(OrbitL10n.tr("Workspace Tools")) {
        Button {
            OrbitHaptics.trigger(.selection)
            store.openWorkspaceFiles(hostId: scopedHostId)
        } label: {
            Text(OrbitL10n.tr("Files"))
            if !store.workspaceFilesList.isEmpty {
                Text("\(store.workspaceFilesList.count)")
            }
            Image(systemName: "folder")
        }

        Button {
            OrbitHaptics.trigger(.selection)
            if canShowInlineInspector {
                store.refreshGitReview()
                store.padInspectorTab = .diff
                store.syncSidePanelScopeOpenTab(.diff)
                OrbitMotion.withResolvedAnimation(OrbitMotion.panel) {
                    store.isPadDiffInspectorVisible = true
                }
            } else {
                store.openGitDiff()
            }
        } label: {
            Text(OrbitL10n.tr("Git Review"))
            if let diffSubtitle = ctx.diffMenuSubtitle {
                Text(diffSubtitle)
            }
            Image(systemName: "arrow.left.arrow.right")
        }

        Button {
            OrbitHaptics.trigger(.selection)
            store.openTerminal(hostId: scopedHostId)
        } label: {
            Text(OrbitL10n.tr("Terminal"))
            if ctx.terminalCount > 0 {
                Text(OrbitL10n.fmt("%d active", ctx.terminalCount))
            }
            Image(systemName: "terminal")
        }

        if let ws = store.activeWorkspace {
            Button {
                OrbitHaptics.trigger(.selection)
                store.openWorkspaceBoard(workspaceId: ws.workspaceId, hostId: scopedHostId)
            } label: {
                Text(OrbitL10n.tr("Mission Board"))
                if ws.boardRevision > 0 {
                    Text("v\(ws.boardRevision)")
                }
                Image(systemName: "doc.richtext")
            }

            if let hid = scopedHostId {
                Button {
                    onOpenWorkspaceScripts(hid, ws.workspaceId, ws.title)
                } label: {
                    let runningScripts = store.workspaceScripts(hostId: hid, workspaceId: ws.workspaceId)
                        .filter { $0.status == .running }
                        .count
                    Text(OrbitL10n.tr("Dev Scripts"))
                    if runningScripts > 0 {
                        Text(OrbitL10n.fmt("%d running", runningScripts))
                    }
                    Image(systemName: "play.rectangle")
                }
            }

            let hasWorktreeHandoff = ws.isWorktree
                || (ctx.activeAgent?.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                || store.activeWorkspacePeers.contains(where: {
                    $0.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                })
            if hasWorktreeHandoff {
                Button {
                    onOpenWorktreeHandoff(scopedHostId, ws.workspaceId)
                } label: {
                    Label(OrbitL10n.tr("Worktree Handoff"), systemImage: "arrow.triangle.branch")
                }
            }
        }

        if let aid = ctx.activeAgent?.agentId, store.activeWorkspace == nil {
            let curatedWorkspaces = store.activeProjectCuratedWorkspaces
            if !curatedWorkspaces.isEmpty {
                Menu {
                    Section {
                        ForEach(curatedWorkspaces, id: \.workspaceId) { ws in
                            Button {
                                store.moveAgentToWorkspace(
                                    agentId: aid,
                                    targetWorkspaceId: ws.workspaceId,
                                    hostId: scopedHostId
                                )
                            } label: {
                                Label(ws.title, systemImage: "square.stack.3d.up")
                            }
                        }
                    }
                    Section {
                        Button {
                            let proj = store.activeProjectGroup
                            store.presentSheetSafely(.createWorkspace(
                                hostId: scopedHostId,
                                projectRoot: store.activeProjectRoot,
                                projectName: proj?.name ?? OrbitFormatters.shortPath(store.activeProjectRoot),
                                isGitRepo: proj?.isGitRepo ?? store.isActiveCwdGitRepo,
                                moveAgentId: aid
                            ))
                        } label: {
                            Label(OrbitL10n.tr("New Mission Workspace…"), systemImage: "plus.rectangle.on.folder")
                        }
                    }
                } label: {
                    Label(OrbitL10n.tr("Group into Workspace…"), systemImage: "tray.and.arrow.up")
                }
            }
        }
    }
}

private struct WorkspaceHeaderTitleLabel: View, Equatable {
    let primaryTitle: String
    let subtitleParts: HeaderSubtitleParts
    let subtitleKind: OrbitHeaderSubtitleKind
    let degradedTone: OrbitHeaderDegradedTone
    let showsTitleChevron: Bool
    let isDark: Bool

    @Environment(\.orbitPalette) private var palette
    @ScaledMetric(relativeTo: .headline) private var singleLineTitleSize: CGFloat = 17
    @ScaledMetric(relativeTo: .headline) private var sessionTitleSize: CGFloat = 16
    @ScaledMetric(relativeTo: .caption) private var subtitleSize: CGFloat = 12
    @ScaledMetric(relativeTo: .caption2) private var inlineGlyphSize: CGFloat = 11
    @ScaledMetric(relativeTo: .caption2) private var chevronGlyphSize: CGFloat = 10

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.primaryTitle == rhs.primaryTitle
            && lhs.subtitleParts == rhs.subtitleParts
            && lhs.subtitleKind == rhs.subtitleKind
            && lhs.degradedTone == rhs.degradedTone
            && lhs.showsTitleChevron == rhs.showsTitleChevron
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let hasSubtitle = !subtitleParts.isEmpty
        VStack(alignment: .leading, spacing: 1) {
            Text(primaryTitle)
                .font(.system(size: hasSubtitle ? sessionTitleSize : singleLineTitleSize, weight: .semibold, design: .default))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            if hasSubtitle {
                HStack(spacing: 4) {
                    switch degradedTone {
                    case .none:
                        if subtitleKind == .worktreeBranch || subtitleKind == .hostWorktree {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: inlineGlyphSize, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                    case .connecting:
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 10)
                    case .warning:
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    case .danger:
                        Circle()
                            .fill(palette.danger)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }

                    segmentedSubtitleText

                    if showsTitleChevron {
                        Image(systemName: "chevron.down")
                            .font(.system(size: chevronGlyphSize, weight: .semibold))
                            .foregroundStyle(palette.fgMuted.opacity(0.75))
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.xs)
        .padding(.vertical, OrbitSpacing.xs)
        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var segmentedSubtitleText: some View {
        let color = subtitleColor(for: degradedTone)
        let font = Font.system(size: subtitleSize, weight: .regular, design: .default).monospacedDigit()
        if let trailing = subtitleParts.trailing, !trailing.isEmpty {
            HStack(spacing: 3) {
                Text(subtitleParts.leading)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(subtitleParts.leadingTruncation.swiftUI)
                    .layoutPriority(subtitleParts.leadingPriority)

                if let separator = subtitleParts.separator, !separator.isEmpty {
                    Text(separator)
                        .font(font)
                        .foregroundStyle(color.opacity(0.72))
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(2)
                        .accessibilityHidden(true)
                }

                Text(trailing)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(subtitleParts.trailingTruncation.swiftUI)
                    .layoutPriority(subtitleParts.trailingPriority)
            }
        } else {
            Text(subtitleParts.leading)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(subtitleParts.leadingTruncation.swiftUI)
        }
    }

    private func subtitleColor(for tone: OrbitHeaderDegradedTone) -> Color {
        switch tone {
        case .none: return palette.fgMuted
        case .connecting: return palette.fgSecondary
        case .warning: return palette.warning
        case .danger: return palette.danger
        }
    }
}

private struct WorkspaceHeaderTitleTrigger: View {
    let ctx: WorkspaceHeaderContext
    let onOpenWorkspaceScripts: (String, String, String) -> Void
    let onOpenWorktreeHandoff: (String?, String) -> Void

    @Environment(\.orbitPalette) private var palette
    @ScaledMetric(relativeTo: .headline) private var singleLineTitleSize: CGFloat = 17

    var body: some View {
        let model = ctx.model
        let subtitle = ctx.renderedSubtitleText
        let combinedAccessibilityLabel = subtitle.isEmpty
            ? ctx.primaryTitle
            : "\(ctx.primaryTitle), \(subtitle)"
        let titleLabel = WorkspaceHeaderTitleLabel(
            primaryTitle: ctx.primaryTitle,
            subtitleParts: ctx.subtitleParts,
            subtitleKind: model.subtitleKind,
            degradedTone: model.degradedTone,
            showsTitleChevron: model.showsTitleChevron,
            isDark: palette.isDark
        )

        if model.mode == .draft {
            EmptyView()
        } else if model.titleAction == .pairHost {
            Button {
                OrbitHaptics.trigger(.selection)
                ctx.store.presentSheetSafely(.qrPair)
            } label: {
                Text(ctx.primaryTitle)
                    .font(.system(size: singleLineTitleSize, weight: .semibold, design: .default))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .padding(.horizontal, OrbitSpacing.xs)
                    .padding(.vertical, OrbitSpacing.xs)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Pair Host"))
            .accessibilityHint(OrbitL10n.tr("Opens QR code pairing to add a host"))
        } else if model.titleAction == .reconnect, let host = ctx.activeHost {
            Button {
                OrbitHaptics.trigger(.selection)
                ctx.store.reconnectHost(host.hostId)
            } label: {
                titleLabel.equatable()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(combinedAccessibilityLabel)
            .accessibilityHint(OrbitL10n.tr("Reconnects to this host"))
        } else if model.titleAction == .workspaceMenu {
            Menu {
                workspaceHeaderEnvironmentMenuItems(
                    store: ctx.store,
                    canShowInlineInspector: ctx.canShowInlineInspector,
                    ctx: ctx,
                    onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                    onOpenWorktreeHandoff: onOpenWorktreeHandoff
                )
            } label: {
                titleLabel.equatable()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(combinedAccessibilityLabel)
            .accessibilityHint(OrbitL10n.tr("Opens workspace actions and connection details"))
        } else {
            titleLabel
                .equatable()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(combinedAccessibilityLabel)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

@MainActor
@ViewBuilder
private func workspaceHeaderMoreMenuItems(
    store: OrbitIosStore,
    palette: OrbitPalette,
    canShowInlineInspector: Bool,
    ctx: WorkspaceHeaderContext,
    isWideBriefingLayout: Bool = false,
    isBriefingRailVisible: Bool = false,
    isCompactingContext: Bool = false,
    isForkingConversation: Bool = false,
    onToggleBriefingRail: @escaping () -> Void = {},
    onOpenWorkspaceScripts: @escaping (String, String, String) -> Void,
    onOpenWorktreeHandoff: @escaping (String?, String) -> Void,
    onOpenContextOccupancy: @escaping () -> Void,
    onForkConversation: @escaping (String, String, Bool) -> Void,
    onCompactContext: @escaping (String, String) -> Void
) -> some View {
    if ctx.model.mode == .overview || ctx.model.mode == .paSetup {
        EmptyView()
    } else {
        let scopedHostId = ctx.scopedHostId

        if isWideBriefingLayout && ctx.model.mode == .personalAgent {
            Section {
                Button {
                    OrbitHaptics.trigger(.selection)
                    onToggleBriefingRail()
                } label: {
                    Label(
                        isBriefingRailVisible
                            ? OrbitL10n.tr("Hide Briefing")
                            : OrbitL10n.tr("Show Briefing"),
                        systemImage: "sidebar.right"
                    )
                }
            }
        }

        if let agent = ctx.activeAgent {
            let scopedOccupancy = ctx.scopedContextOccupancy
            let occupancyTier: OrbitOccupancyTier = scopedOccupancy.map {
                OrbitContextOccupancyLogic.tier(forPercent: $0.occupancyPercent)
            } ?? .normal

            // Parity-6: Top native telemetry Section for Context Window (strictly zero badge dot on `•••`!).
            if !agent.isPersonalRouter {
                Section {
                    Button {
                        onOpenContextOccupancy()
                    } label: {
                        OrbitContextOccupancyMenuLabel(breakdown: scopedOccupancy)
                    }
                }
            }

            // Preserve Workspace Tools access in `.subagent` mode where the title menu is disabled.
            if ctx.model.mode == .subagent {
                Section {
                    Menu {
                        workspaceHeaderEnvironmentMenuItems(
                            store: store,
                            canShowInlineInspector: canShowInlineInspector,
                            ctx: ctx,
                            onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                            onOpenWorktreeHandoff: onOpenWorktreeHandoff
                        )
                    } label: {
                        Label(OrbitL10n.tr("Workspace Tools"), systemImage: "wrench.and.screwdriver")
                    }
                }
            }

            // Pure Conversation Actions (1:1 aligned with Desktop TopBar `•••` menu)
            Section {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.isStageFindBarVisible = true
                } label: {
                    Label(OrbitL10n.tr("Find in Chat"), systemImage: "magnifyingglass")
                }

                if !agent.isPersonalRouter {
                    let subagentCount = ctx.subagentCount
                    let bgRunningCount = store.activeRunningBackgroundTaskCount
                    if subagentCount > 0 || bgRunningCount > 0 {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.presentSheetSafely(.subagentsList)
                        } label: {
                            Text(OrbitL10n.tr("Subagents"))
                            if subagentCount > 0 {
                                Text("\(subagentCount)")
                            } else if bgRunningCount > 0 {
                                Text(OrbitL10n.fmt("%d running", bgRunningCount))
                            }
                            Image(systemName: "person.2")
                        }
                    }

                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.openSideQuestion()
                    } label: {
                        Text(OrbitL10n.tr("Side Question (/btw)"))
                        if !store.activeSideQuestions.isEmpty {
                            Text("\(store.activeSideQuestions.count)")
                        }
                        Image(systemName: "bubble.left.and.bubble.right")
                    }

                    Button {
                        if let hid = scopedHostId {
                            onCompactContext(hid, agent.agentId)
                        }
                    } label: {
                        Text(isCompactingContext ? OrbitL10n.tr("Compacting…") : OrbitL10n.tr("Compact Context"))
                        if !isCompactingContext && occupancyTier == .critical {
                            Text(OrbitL10n.tr("Context nearly full"))
                        } else if !isCompactingContext && occupancyTier == .warning {
                            Text(OrbitL10n.tr("Recommended"))
                        }
                        if !isCompactingContext && occupancyTier == .critical {
                            Image(systemName: "rectangle.compress.vertical")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(palette.danger, palette.danger)
                        } else if !isCompactingContext && occupancyTier == .warning {
                            Image(systemName: "rectangle.compress.vertical")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(palette.warning, palette.warning)
                        } else {
                            Image(systemName: "rectangle.compress.vertical")
                        }
                    }
                    .disabled(isCompactingContext || scopedHostId == nil)
                }
            }

            if !agent.isPersonalRouter {
                Section {
                    if let hid = scopedHostId {
                        Button {
                            onForkConversation(hid, agent.agentId, false)
                        } label: {
                            Label(
                                isForkingConversation ? OrbitL10n.tr("Forking…") : OrbitL10n.tr("Fork"),
                                systemImage: "arrow.triangle.branch"
                            )
                        }
                        .disabled(isForkingConversation)

                        if store.isActiveCwdGitRepo {
                            Button {
                                onForkConversation(hid, agent.agentId, true)
                            } label: {
                                Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "folder.badge.plus")
                            }
                            .disabled(isForkingConversation)
                        }

                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.togglePinThread(hostId: hid, agentId: agent.agentId)
                        } label: {
                            Label(
                                ctx.isPinned ? OrbitL10n.tr("Unpin") : OrbitL10n.tr("Pin"),
                                systemImage: ctx.isPinned ? "pin.slash" : "pin"
                            )
                        }

                        Button {
                            store.renameTarget = .agent(
                                hostId: hid,
                                agentId: agent.agentId,
                                currentTitle: agent.title,
                                currentHandle: agent.handle
                            )
                        } label: {
                            Label(OrbitL10n.tr("Rename"), systemImage: "pencil")
                        }
                    }
                }
            }

            Section {
                if let hid = scopedHostId {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.copyThreadTranscript(hostId: hid, agentId: agent.agentId)
                    } label: {
                        Label(OrbitL10n.tr("Copy Transcript"), systemImage: "doc.on.doc")
                    }
                }

                Button {
                    OrbitHaptics.trigger(.selection)
                    store.presentSheetSafely(.transcriptExport)
                } label: {
                    Label(OrbitL10n.tr("Export Transcript"), systemImage: "square.and.arrow.up")
                }
            }

            if !agent.isPersonalRouter {
                Section {
                    if ctx.parentAgentId != nil {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.detachAgent(agent.agentId, hostId: scopedHostId)
                        } label: {
                            Label(OrbitL10n.tr("Detach Subagent"), systemImage: "arrow.up.right.square")
                        }
                    }

                    Button(role: .destructive) {
                        OrbitHaptics.trigger(.warning)
                        if let pid = ctx.parentAgentId, !pid.isEmpty {
                            let phid = ctx.parentHostId
                            store.archiveManagedSubagent(
                                agent.agentId,
                                childHostId: scopedHostId,
                                parentHostId: phid
                            )
                            ctx.navigateBackToParent(hostId: phid, agentId: pid)
                        } else {
                            store.archiveSession(agent.agentId, hostId: scopedHostId)
                        }
                    } label: {
                        Label {
                            Text(OrbitL10n.tr("Archive"))
                        } icon: {
                            Image(systemName: "archivebox")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(palette.danger, palette.danger)
                        }
                    }
                    .tint(nil)
                }
            }
        } else {
            // Draft state: keep workspace tools directly reachable from `•••`.
            workspaceHeaderEnvironmentMenuItems(
                store: store,
                canShowInlineInspector: canShowInlineInspector,
                ctx: ctx,
                onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                onOpenWorktreeHandoff: onOpenWorktreeHandoff
            )
        }
    }
}

@MainActor
private struct ArchiveUndoPlacement<Banner: View>: View {
    @Environment(\.orbitStageDockMetrics) private var dockMetrics
    let viewportHeight: CGFloat
    let headerHeight: CGFloat
    let banner: Banner

    init(
        viewportHeight: CGFloat,
        headerHeight: CGFloat = OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2,
        @ViewBuilder banner: () -> Banner
    ) {
        self.viewportHeight = viewportHeight
        self.headerHeight = headerHeight
        self.banner = banner()
    }

    var body: some View {
        let clearance = max(76, (dockMetrics?.bottomDockHeight ?? 0) + 12)
        let topClearance = headerHeight + (dockMetrics?.topChromeHeight ?? 0) + OrbitSpacing.sm
        let placeAtTop = viewportHeight < clearance + 120
        banner
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(placeAtTop ? .top : .bottom, placeAtTop ? topClearance : clearance)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placeAtTop ? .top : .bottom)
    }
}

// The two panes are built once by the shell. Interactive translation only invalidates this wrapper.
@MainActor
private extension View {
    @ViewBuilder
    func orbitScopedDrawerOffset<V: Equatable>(x: CGFloat, animation: Animation?, value: V) -> some View {
        if #available(iOS 17.0, *) {
            self.animation(animation) { content in
                content.offset(x: x)
            }
        } else {
            self.offset(x: x)
                .animation(animation, value: value)
        }
    }

    @ViewBuilder
    func orbitScopedDrawerOpacity<V: Equatable>(_ opacity: Double, animation: Animation?, value: V) -> some View {
        if #available(iOS 17.0, *) {
            self.animation(animation) { content in
                content.opacity(opacity)
            }
        } else {
            self.opacity(opacity)
                .animation(animation, value: value)
        }
    }
}

private struct CompactDrawerTransition<Stage: View, Drawer: View>: View {
    let isEnabled: Bool
    let requireSafeEdgeForOpen: Bool
    let isModalPresented: Bool
    let canWarmMountDrawer: Bool
    @Binding var isOpen: Bool
    let drawerWidth: CGFloat
    let reduceMotion: Bool
    let onDismissKeyboard: () -> Void
    let stage: Stage
    let drawer: Drawer

    @Environment(\.orbitPalette) private var palette
    @State private var dragTranslation: CGFloat = 0
    @State private var isActivelyDragging = false
    @State private var isDrawerMounted = false
    @State private var isDrawerSettling = false
    @State private var activeSpring: Animation = OrbitMotion.drawerSpring
    @State private var settlingTask: Task<Void, Never>?
    @State private var settlingGeneration: UInt64 = 0

    init(
        isEnabled: Bool = true,
        requireSafeEdgeForOpen: Bool = false,
        isModalPresented: Bool = false,
        canWarmMountDrawer: Bool = true,
        isOpen: Binding<Bool>,
        drawerWidth: CGFloat,
        reduceMotion: Bool,
        onDismissKeyboard: @escaping () -> Void,
        @ViewBuilder stage: () -> Stage,
        @ViewBuilder drawer: () -> Drawer
    ) {
        self.isEnabled = isEnabled
        self.requireSafeEdgeForOpen = requireSafeEdgeForOpen
        self.isModalPresented = isModalPresented
        self.canWarmMountDrawer = canWarmMountDrawer
        _isOpen = isOpen
        self.drawerWidth = drawerWidth
        self.reduceMotion = reduceMotion
        self.onDismissKeyboard = onDismissKeyboard
        self.stage = stage()
        self.drawer = drawer()
    }

    private var progress: CGFloat {
        guard isEnabled, drawerWidth > 0 else { return 0 }
        let base: CGFloat = isOpen ? drawerWidth : 0
        return min(1, max(0, (base + dragTranslation) / drawerWidth))
    }

    var body: some View {
        let currentProgress = progress
        let showCompactDrawer = isEnabled && (isDrawerMounted || isOpen || currentProgress > 0 || isDrawerSettling)
        let drawerSlideAnimation: Animation? = (isEnabled && !isActivelyDragging)
            ? OrbitMotion.resolve(activeSpring, reduceMotion: reduceMotion)
            : nil
        let stageOffsetX: CGFloat = isEnabled ? drawerWidth * currentProgress : 0
        let scrimOpacity: Double = (isEnabled && (currentProgress > 0 || isDrawerSettling))
            ? (palette.isDark ? 0.38 : 0.14) * Double(currentProgress)
            : 0
        let edgeShadowOpacity: Double = (palette.isDark ? 0.24 : 0.065) * Double(currentProgress)

        return ZStack(alignment: .leading) {
            stage
                .overlay {
                    if isEnabled && (currentProgress > 0 || isDrawerSettling) {
                        Rectangle()
                            .fill(Color.black)
                            .orbitScopedDrawerOpacity(scrimOpacity, animation: drawerSlideAnimation, value: isOpen)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay {
                    // Release Stage hit-testing as soon as `isOpen` flips false (zero 650ms settle stall).
                    if isEnabled && isOpen {
                        Rectangle()
                            .fill(Color.clear)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                closeDrawer()
                            }
                            .accessibilityLabel(OrbitL10n.tr("Close Sidebar"))
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction {
                                closeDrawer()
                            }
                    }
                }
                .orbitScopedDrawerOffset(x: stageOffsetX, animation: drawerSlideAnimation, value: isOpen)
                .accessibilityHidden(isEnabled && isOpen)
                .ignoresSafeArea(.keyboard, edges: (isEnabled && isOpen) ? .bottom : [])

            if showCompactDrawer {
                HStack(spacing: 0) {
                    drawer
                    // Zero-cost edge depth feather (avoids offscreen alpha shadow blur over List + Liquid Glass).
                    LinearGradient(
                        colors: [Color.black, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .orbitScopedDrawerOpacity(edgeShadowOpacity, animation: drawerSlideAnimation, value: isOpen)
                    .frame(width: 14)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .orbitScopedDrawerOffset(
                    x: drawerWidth * (currentProgress - 1),
                    animation: drawerSlideAnimation,
                    value: isOpen
                )
                .opacity(currentProgress > 0 || isOpen || isDrawerSettling ? 1 : 0)
                .allowsHitTesting(isOpen)
                .accessibilityHidden(!isOpen)
                .accessibilityAction(.escape) {
                    if isOpen { closeDrawer() }
                }
                .ignoresSafeArea(.keyboard, edges: isOpen ? [] : .bottom)
            }
        }
        .background {
            DrawerEdgePanBridge(
                isEnabled: isEnabled && !isModalPresented,
                requireSafeEdgeForOpen: requireSafeEdgeForOpen,
                isDrawerOpen: isOpen,
                drawerWidth: drawerWidth,
                onBegan: {
                    isActivelyDragging = true
                    cancelSettling()
                    onDismissKeyboard()
                },
                onChanged: { translation, isClosing in
                    if !isClosing && translation > 0 {
                        isDrawerMounted = true
                    }
                    dragTranslation = translation
                },
                onEnded: finishPan
            )
            .ignoresSafeArea(edges: .horizontal)
            .allowsHitTesting(false)
        }
        .task(id: isEnabled && canWarmMountDrawer) {
            // Warm-mount the compact drawer after initial fleet hydration settles so offscreen
            // List mounting never collides with the 0 -> N host hydration structural transition.
            guard isEnabled, canWarmMountDrawer, !isDrawerMounted else { return }
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isEnabled, canWarmMountDrawer else { return }
            isDrawerMounted = true
        }
        .onAppear {
            if isEnabled {
                isDrawerMounted = isDrawerMounted || isOpen
            } else {
                dragTranslation = 0
                isDrawerSettling = false
            }
        }
        .onChange(of: isEnabled) { enabled in
            if !enabled {
                cancelSettling()
                isDrawerSettling = false
                isActivelyDragging = false
                dragTranslation = 0
                activeSpring = OrbitMotion.drawerSpring
            }
        }
        .onChange(of: drawerWidth) { _ in
            if !isActivelyDragging {
                activeSpring = OrbitMotion.drawerSpring
            }
        }
        .onChange(of: isOpen) { open in
            guard isEnabled else {
                cancelSettling()
                isDrawerSettling = false
                dragTranslation = 0
                activeSpring = OrbitMotion.drawerSpring
                return
            }
            if !isActivelyDragging && !isDrawerSettling {
                activeSpring = OrbitMotion.drawerSpring
            }
            if open {
                isDrawerMounted = true
                cancelSettling()
                isDrawerSettling = false
                onDismissKeyboard()
            } else if reduceMotion {
                cancelSettling()
                isDrawerSettling = false
                activeSpring = OrbitMotion.drawerSpring
            } else if !isDrawerSettling {
                isDrawerSettling = true
                armSettlingFallback()
            }
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
        .onChange(of: reduceMotion) { reduced in
            if reduced && !isOpen {
                cancelSettling()
                isDrawerSettling = false
            }
        }
        .onDisappear { cancelSettling() }
    }

    private func finishPan(translation: CGFloat, velocity: CGFloat, isClosing: Bool, cancelled: Bool) {
        isActivelyDragging = false
        guard isEnabled, drawerWidth > 0 else {
            dragTranslation = 0
            return
        }
        if isClosing {
            let clamped = min(0, max(-drawerWidth, translation))
            let shouldClose = !cancelled && (clamped < -64 || clamped + velocity * 0.18 < -130)
            let startX = drawerWidth + clamped
            let targetX: CGFloat = shouldClose ? 0 : drawerWidth
            let spring = releaseSpring(startX: startX, targetX: targetX, velocity: velocity)
            activeSpring = spring
            runDrawerAnimation(spring: spring, keepVisibleUntilSettled: shouldClose) {
                dragTranslation = 0
                if shouldClose { isOpen = false }
            }
        } else {
            let clamped = max(0, min(drawerWidth, translation))
            let shouldOpen = !cancelled && (clamped > 72 || clamped + velocity * 0.18 > 140)
            let startX = clamped
            let targetX: CGFloat = shouldOpen ? drawerWidth : 0
            let spring = releaseSpring(startX: startX, targetX: targetX, velocity: velocity)
            activeSpring = spring
            runDrawerAnimation(spring: spring, keepVisibleUntilSettled: !shouldOpen && clamped > 0) {
                dragTranslation = 0
                if shouldOpen { isOpen = true }
            }
            if shouldOpen { OrbitHaptics.trigger(.selection) }
        }
    }

    private func closeDrawer() {
        onDismissKeyboard()
        activeSpring = OrbitMotion.drawerSpring
        runDrawerAnimation(spring: OrbitMotion.drawerSpring, keepVisibleUntilSettled: true) {
            dragTranslation = 0
            isOpen = false
        }
    }

    private func releaseSpring(startX: CGFloat, targetX: CGFloat, velocity: CGFloat) -> Animation {
        if #available(iOS 17.0, *) {
            let delta = targetX - startX
            let normalizedVelocity: Double = {
                guard abs(delta) > 1.0, velocity.isFinite else { return 0.0 }
                let raw = Double(velocity / delta)
                return min(12.0, max(-12.0, raw))
            }()
            return .interpolatingSpring(duration: 0.28, bounce: 0.0, initialVelocity: normalizedVelocity)
        }
        return OrbitMotion.drawerSpring
    }

    private func runDrawerAnimation(
        spring: Animation,
        keepVisibleUntilSettled: Bool,
        mutations: () -> Void
    ) {
        if reduceMotion {
            cancelSettling()
            isDrawerSettling = false
            mutations()
            return
        }
        if keepVisibleUntilSettled {
            cancelSettling()
            isDrawerSettling = true
            let generation = settlingGeneration
            if #available(iOS 17.0, *) {
                withAnimation(spring, completionCriteria: .removed) {
                    mutations()
                } completion: {
                    Task { @MainActor in
                        releaseSettling(generation: generation)
                    }
                }
                return
            }
            withAnimation(spring, mutations)
            armSettlingFallback()
        } else {
            let generation = settlingGeneration
            if #available(iOS 17.0, *) {
                withAnimation(spring, completionCriteria: .removed) {
                    mutations()
                } completion: {
                    Task { @MainActor in
                        if !isActivelyDragging && generation == settlingGeneration {
                            activeSpring = OrbitMotion.drawerSpring
                        }
                    }
                }
            } else {
                withAnimation(spring, mutations)
            }
        }
    }

    private func armSettlingFallback() {
        settlingTask?.cancel()
        let generation = settlingGeneration
        settlingTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 340_000_000)
            } catch {
                return
            }
            releaseSettling(generation: generation)
        }
    }

    private func releaseSettling(generation: UInt64) {
        guard !isOpen, dragTranslation == 0, !isActivelyDragging, generation == settlingGeneration else { return }
        settlingTask?.cancel()
        settlingTask = nil
        isDrawerSettling = false
        activeSpring = OrbitMotion.drawerSpring
    }

    private func cancelSettling() {
        settlingTask?.cancel()
        settlingTask = nil
        settlingGeneration &+= 1
    }
}

@MainActor
private final class DrawerArbitratedPanGestureRecognizer: UIPanGestureRecognizer {
    var shouldFailOnEarlyMove: (@MainActor (CGPoint, CGPoint) -> Bool)?
    private var startPointInView: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first {
            startPointInView = touch.location(in: view)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible, let start = startPointInView, let touch = touches.first {
            let current = touch.location(in: view)
            if shouldFailOnEarlyMove?(start, current) == true {
                state = .failed
                return
            }
        }
        super.touchesMoved(touches, with: event)
    }

    override func reset() {
        startPointInView = nil
        super.reset()
    }
}

// Install the unified open/close drawer recognizer on the window via a non-interactive probe.
// No transparent view covers Stage; Parity-2 horizontal UIScrollView arbitration protects tables/code/diffs/strips.
private struct DrawerEdgePanBridge: UIViewRepresentable {
    let isEnabled: Bool
    let requireSafeEdgeForOpen: Bool
    let isDrawerOpen: Bool
    let drawerWidth: CGFloat
    let onBegan: () -> Void
    let onChanged: (CGFloat, Bool) -> Void
    let onEnded: (CGFloat, CGFloat, Bool, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WindowProbe {
        let view = WindowProbe()
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        coordinator.probe = view
        view.onWindowChange = { [weak coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateUIView(_ view: WindowProbe, context: Context) {
        let coordinator = context.coordinator
        coordinator.isUpdatingUIView = true
        defer { coordinator.isUpdatingUIView = false }
        coordinator.requireSafeEdgeForOpen = requireSafeEdgeForOpen
        coordinator.isDrawerOpen = isDrawerOpen
        coordinator.drawerWidth = drawerWidth
        coordinator.onBegan = onBegan
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        if coordinator.pan.isEnabled != isEnabled {
            coordinator.pan.isEnabled = isEnabled
        }
    }

    static func dismantleUIView(_ view: WindowProbe, coordinator: Coordinator) {
        coordinator.attach(to: nil)
        view.onWindowChange = nil
    }

    final class WindowProbe: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private struct WeakScrollView {
            weak var view: UIScrollView?
        }

        private static let safeEdgeWidth: Double = 32.0
        private static let earlyMoveDeadzone: Double = 4.0
        private static let verticalCancelRatio: Double = 1.0

        weak var probe: WindowProbe?
        weak var activeHostRootView: UIView?
        var isUpdatingUIView = false
        var requireSafeEdgeForOpen = false
        var isDrawerOpen = false
        var drawerWidth: CGFloat = OrbitSpacing.drawerWidth
        var onBegan: (() -> Void)?
        var onChanged: ((CGFloat, Bool) -> Void)?
        var onEnded: ((CGFloat, CGFloat, Bool, Bool) -> Void)?

        private var panLock: OrbitDrawerPanLock = .undecided
        private var isClosingGesture = false
        private var isTouchTracked = false
        private var isTouchInSafeEdge = false
        private var isTouchRTL = false
        private var trackedHorizontalScrollers: [WeakScrollView] = []
        private var initialMaxScrollerOffset: Double = 0.0
        private var didEmitBegan = false

        lazy var pan: DrawerArbitratedPanGestureRecognizer = {
            let pan = DrawerArbitratedPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.shouldFailOnEarlyMove = { [weak self] start, current in
                self?.evaluateEarlyFailure(start: start, current: current) ?? false
            }
            return pan
        }()

        func attach(to window: UIWindow?) {
            guard pan.view !== window else { return }
            resetTracking()
            pan.view?.removeGestureRecognizer(pan)
            window?.addGestureRecognizer(pan)
        }

        private func resetTracking() {
            panLock = .undecided
            isTouchTracked = false
            isTouchInSafeEdge = false
            isClosingGesture = false
            trackedHorizontalScrollers.removeAll(keepingCapacity: true)
            initialMaxScrollerOffset = 0.0
            activeHostRootView = nil
            didEmitBegan = false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Never reset active single-finger tracking when a stray second finger/palm touches the window;
            // otherwise `didEmitBegan` is cleared mid-drag and the drawer remains frozen halfway open.
            if gestureRecognizer.state == .began
                || gestureRecognizer.state == .changed
                || (isTouchTracked && didEmitBegan) {
                return false
            }
            resetTracking()
            guard let probe,
                  let window = probe.window,
                  window.windowLevel == .normal,
                  !Self.hasPresentedModal(in: window),
                  let hostRoot = Self.nearestHostingRootView(for: probe),
                  let touchView = touch.view,
                  touchView.isDescendant(of: hostRoot) else {
                return false
            }

            let windowPoint = touch.location(in: window)
            let probePoint = touch.location(in: probe)
            guard probePoint.y >= 0, probePoint.y <= probe.bounds.height else {
                return false
            }

            let isRTL = probe.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let inSafeEdge = OrbitDrawerGestureArbitration.isWithinSafeEdge(
                locationX: Double(windowPoint.x),
                containerWidth: Double(window.bounds.width),
                safeAreaLeading: Double(window.safeAreaInsets.left),
                safeAreaTrailing: Double(window.safeAreaInsets.right),
                edgeWidth: Self.safeEdgeWidth,
                isRTL: isRTL
            )
            let closing = isDrawerOpen

            if !closing {
                if requireSafeEdgeForOpen {
                    guard inSafeEdge else {
                        return false
                    }
                } else {
                    guard inSafeEdge || probe.bounds.contains(probePoint) else {
                        return false
                    }
                }
            } else {
                guard probe.bounds.contains(probePoint) else {
                    return false
                }
            }

            if OrbitDrawerGestureExclusionRegistry.shared.contains(windowPoint: windowPoint, in: window) {
                return false
            }

            if Self.isInsideExcludedControl(touchView, upTo: hostRoot, isInSafeEdge: inSafeEdge && !closing) {
                return false
            }

            let horizontalScrollers = Self.collectAncestorHorizontalScrollers(from: touchView, upTo: hostRoot)
            let initialOffset = Self.maxCompetingOffset(
                for: horizontalScrollers,
                isClosing: closing,
                isRTL: isRTL
            )

            // Snapshot initial offset on touch-down: if scrolled past epsilon (> 0.5pt),
            // lock the entire gesture to horizontal scroll so mid-stroke reversals never pull the drawer.
            if !horizontalScrollers.isEmpty && initialOffset > OrbitDrawerGestureArbitration.leftEdgeEpsilon {
                panLock = .lockToHorizontalScroll
                return false
            }

            activeHostRootView = hostRoot
            isClosingGesture = closing
            isTouchTracked = true
            isTouchInSafeEdge = inSafeEdge
            isTouchRTL = isRTL
            trackedHorizontalScrollers = horizontalScrollers.map(WeakScrollView.init)
            initialMaxScrollerOffset = initialOffset
            panLock = .undecided
            return true
        }

        private func evaluateEarlyFailure(start: CGPoint, current: CGPoint) -> Bool {
            guard isTouchTracked else { return true }
            if panLock == .lockToHorizontalScroll { return true }
            let dx = Double(current.x - start.x)
            let dy = Double(current.y - start.y)
            let distance = hypot(dx, dy)
            guard distance >= Self.earlyMoveDeadzone else { return false }

            let liveScrollers = trackedHorizontalScrollers.compactMap(\.view)
            let hasHorizontal = !liveScrollers.isEmpty
            let effectiveOffset = max(
                initialMaxScrollerOffset,
                Self.maxCompetingOffset(for: liveScrollers, isClosing: isClosingGesture, isRTL: isTouchRTL)
            )
            let forwardDx = isTouchRTL ? -dx : dx

            if isClosingGesture {
                let decision = OrbitDrawerGestureArbitration.evaluateCloseStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerTrailingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )
                if decision == .lockToHorizontalScroll || forwardDx > Self.earlyMoveDeadzone {
                    panLock = .lockToHorizontalScroll
                    return true
                }
            } else {
                let decision = OrbitDrawerGestureArbitration.evaluateOpenStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerLeadingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )
                if decision == .lockToHorizontalScroll || forwardDx < -Self.earlyMoveDeadzone {
                    panLock = .lockToHorizontalScroll
                    return true
                }
            }

            if distance >= 8.0 && abs(dy) > abs(dx) * Self.verticalCancelRatio {
                return true
            }
            return false
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isTouchTracked, panLock != .lockToHorizontalScroll else { return false }
            let translation = pan.translation(in: pan.view)
            let velocity = pan.velocity(in: pan.view)
            let useTranslation = hypot(Double(translation.x), Double(translation.y)) >= 0.5
            let dx = Double(useTranslation ? translation.x : velocity.x)
            let dy = Double(useTranslation ? translation.y : velocity.y)

            let liveScrollers = trackedHorizontalScrollers.compactMap(\.view)
            let hasHorizontal = !liveScrollers.isEmpty
            let effectiveOffset = max(
                initialMaxScrollerOffset,
                Self.maxCompetingOffset(for: liveScrollers, isClosing: isClosingGesture, isRTL: isTouchRTL)
            )

            let decision: OrbitDrawerPanLock = isClosingGesture
                ? OrbitDrawerGestureArbitration.evaluateCloseStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerTrailingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )
                : OrbitDrawerGestureArbitration.evaluateOpenStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerLeadingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )

            panLock = decision
            return decision == .allowDrawer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Yield to FleetDrawerView's native List row trailing/leading `.swipeActions` when open.
            isClosingGesture && Self.isSwipeActionRecognizer(otherGestureRecognizer)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard isTouchTracked,
                  panLock != .lockToHorizontalScroll,
                  let hostRoot = activeHostRootView,
                  !Self.isSwipeActionRecognizer(otherGestureRecognizer),
                  let scrollView = otherGestureRecognizer.view as? UIScrollView,
                  otherGestureRecognizer === scrollView.panGestureRecognizer,
                  scrollView.isDescendant(of: hostRoot) else {
                return false
            }
            return true
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            let rawDx = pan.translation(in: pan.view).x
            let rawVx = pan.velocity(in: pan.view).x
            let forwardDx = isTouchRTL ? -rawDx : rawDx
            let forwardVx = isTouchRTL ? -rawVx : rawVx
            let closing = isClosingGesture
            let clampedTranslation = closing
                ? min(0, max(-drawerWidth, forwardDx))
                : max(0, min(drawerWidth, forwardDx))

            switch pan.state {
            case .began:
                guard panLock == .allowDrawer else { return }
                didEmitBegan = true
                onBegan?()
                onChanged?(clampedTranslation, closing)
            case .changed:
                guard panLock == .allowDrawer, didEmitBegan else { return }
                onChanged?(clampedTranslation, closing)
            case .ended:
                let shouldDeliver = didEmitBegan && panLock == .allowDrawer
                resetTracking()
                guard shouldDeliver else { return }
                deliverEnded(translation: clampedTranslation, velocity: forwardVx, isClosing: closing, cancelled: false)
            case .cancelled, .failed:
                let shouldDeliver = didEmitBegan
                resetTracking()
                guard shouldDeliver else { return }
                deliverEnded(translation: clampedTranslation, velocity: 0, isClosing: closing, cancelled: true)
            default:
                break
            }
        }

        private func deliverEnded(translation: CGFloat, velocity: CGFloat, isClosing: Bool, cancelled: Bool) {
            if isUpdatingUIView {
                DispatchQueue.main.async { [weak self] in
                    self?.onEnded?(translation, velocity, isClosing, cancelled)
                }
            } else {
                onEnded?(translation, velocity, isClosing, cancelled)
            }
        }

        private static func hasPresentedModal(in window: UIWindow) -> Bool {
            guard let root = window.rootViewController else { return false }
            var current: UIViewController? = root
            while let vc = current {
                if let presented = vc.presentedViewController, !presented.isBeingDismissed {
                    return true
                }
                current = vc.presentedViewController
            }
            return false
        }

        private static func nearestHostingRootView(for view: UIView) -> UIView? {
            var responder: UIResponder? = view
            while let current = responder {
                if let vc = current as? UIViewController {
                    return vc.view
                }
                responder = current.next
            }
            return view.window
        }

        private static func isSwipeActionRecognizer(_ recognizer: UIGestureRecognizer) -> Bool {
            let className = NSStringFromClass(type(of: recognizer))
            return className.contains("SwipeAction") || className.contains("SwipeDismiss")
        }

        private static func isInsideExcludedControl(
            _ touchView: UIView,
            upTo rootView: UIView,
            isInSafeEdge: Bool
        ) -> Bool {
            var current: UIView? = touchView
            while let view = current {
                if view is UISlider
                    || view is UISwitch
                    || view is UIStepper
                    || view is UISegmentedControl
                    || view is UIDatePicker {
                    return true
                }
                if let textView = view as? UITextView {
                    if textView.selectedRange.length > 0 {
                        return true
                    }
                    if textView.isFirstResponder && !isInSafeEdge {
                        return true
                    }
                }
                if let textField = view as? UITextField, textField.isFirstResponder && !isInSafeEdge {
                    return true
                }
                if let scrollView = view as? UIScrollView {
                    if scrollView.isDecelerating || scrollView.isDragging {
                        return true
                    }
                    if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                        return true
                    }
                }
                let className = NSStringFromClass(type(of: view))
                if className.contains("SelectionGrabber")
                    || className.contains("SelectionRange")
                    || className.contains("TextLoupe")
                    || className.contains("ScrollIndicator")
                    || className.contains("UIContextMenu")
                    || className.contains("UIPopover")
                    || className.contains("UIAlertController")
                    || className.contains("UISwipeActionPull") {
                    return true
                }
                if view === rootView { break }
                current = view.superview
            }
            return false
        }

        private static func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
            guard scrollView.isScrollEnabled, !scrollView.isHidden, scrollView.alpha > 0.01 else {
                return false
            }
            let scrollableRange = (scrollView.contentSize.width
                + scrollView.adjustedContentInset.left
                + scrollView.adjustedContentInset.right) - scrollView.bounds.width
            return scrollableRange > 1.0
        }

        private static func collectAncestorHorizontalScrollers(
            from touchView: UIView,
            upTo rootView: UIView
        ) -> [UIScrollView] {
            var results: [UIScrollView] = []
            var current: UIView? = touchView
            while let view = current {
                if let scrollView = view as? UIScrollView, isHorizontallyScrollable(scrollView) {
                    results.append(scrollView)
                }
                if view === rootView { break }
                current = view.superview
            }
            return results
        }

        private static func maxCompetingOffset(
            for scrollViews: [UIScrollView],
            isClosing: Bool,
            isRTL: Bool
        ) -> Double {
            var maximum = 0.0
            for scrollView in scrollViews {
                let minX = -scrollView.adjustedContentInset.left
                let maxX = max(
                    minX,
                    scrollView.contentSize.width - scrollView.bounds.width + scrollView.adjustedContentInset.right
                )
                let x = scrollView.contentOffset.x
                let leadingOffset = isRTL ? max(0.0, Double(maxX - x)) : max(0.0, Double(x - minX))
                let trailingOffset = isRTL ? max(0.0, Double(x - minX)) : max(0.0, Double(maxX - x))
                let relevant = isClosing ? trailingOffset : leadingOffset
                if relevant > maximum {
                    maximum = relevant
                }
            }
            return maximum
        }
    }
}

// MARK: - Unified Floating Workspace Stage Pane (iOS 16.4–27 Liquid Glass + Feather Veil)

private struct WorkspaceStagePane: View {
    @ObservedObject var store: OrbitIosStore
    let showSidebarButton: Bool
    var isSidebarVisible: Bool = false
    var isSplitLayout: Bool = false
    let canShowInlineInspector: Bool
    var isWideBriefingLayout: Bool = false
    var isBriefingRailVisible: Bool = false
    var topSafeAreaInset: CGFloat = 0
    var headerLeadingOcclusionInset: CGFloat = 0
    var headerTrailingOcclusionInset: CGFloat = 0
    var isCompactingContext: Bool = false
    var isForkingConversation: Bool = false
    let onToggleSidebar: () -> Void
    var onToggleBriefingRail: () -> Void = {}
    var onOpenWorkspaceScripts: (String, String, String) -> Void = { _, _, _ in }
    var onOpenWorktreeHandoff: (String?, String) -> Void = { _, _ in }
    var onOpenContextOccupancy: () -> Void = {}
    var onForkConversation: (String, String, Bool) -> Void = { _, _, _ in }
    var onCompactContext: (String, String) -> Void = { _, _ in }
    var onHeaderHeightChange: (CGFloat) -> Void = { _ in }

    @Environment(\.orbitPalette) private var palette
    @State private var measuredBarHeight: CGFloat = OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2

    private static var defaultBarHeight: CGFloat {
        OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2
    }

    private func triggerOverviewOrBriefing(ctx: WorkspaceHeaderContext) {
        OrbitHaptics.trigger(.selection)
        if ctx.model.mode == .personalAgent {
            if isWideBriefingLayout {
                onToggleBriefingRail()
            } else {
                store.presentSheetSafely(.personalAgentBriefing)
            }
        } else {
            store.openSessionOverview()
        }
    }

    var body: some View {
        let ctx = WorkspaceHeaderContext(
            store: store,
            canShowInlineInspector: canShowInlineInspector
        )
        let effectiveHeaderHeight = max(Self.defaultBarHeight, measuredBarHeight)

        ZStack(alignment: .top) {
            StreamStageView(
                store: store,
                topHeaderInset: effectiveHeaderHeight,
                isBriefingRailDockedVisible: isWideBriefingLayout && isBriefingRailVisible,
                onOpenBriefingRail: isWideBriefingLayout ? {
                    if !isBriefingRailVisible {
                        onToggleBriefingRail()
                    }
                } : nil,
                onScrolledFromTopChanged: nil
            )

            // Solid status-bar cap + header backdrop; when pinned top chrome (peer strip / find bar / away banner)
            // is visible inside `StreamStageView`, clamp flush at `effectiveHeaderHeight` so pinned chrome is never
            // fogged, and let `StreamStageView` render the feather veil directly beneath the pinned chrome.
            WorkspaceHeaderBackdropVeil(
                topSafeAreaInset: topSafeAreaInset,
                headerHeight: effectiveHeaderHeight
            )

            WorkspaceTopBar(
                store: store,
                showSidebarButton: showSidebarButton,
                isSidebarVisible: isSidebarVisible,
                isSplitLayout: isSplitLayout,
                canShowInlineInspector: canShowInlineInspector,
                isWideBriefingLayout: isWideBriefingLayout,
                isBriefingRailVisible: isBriefingRailVisible,
                headerLeadingOcclusionInset: headerLeadingOcclusionInset,
                headerTrailingOcclusionInset: headerTrailingOcclusionInset,
                isCompactingContext: isCompactingContext,
                isForkingConversation: isForkingConversation,
                onToggleSidebar: onToggleSidebar,
                onToggleBriefingRail: onToggleBriefingRail,
                onTriggerOverviewOrBriefing: { triggerOverviewOrBriefing(ctx: ctx) },
                onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                onOpenWorktreeHandoff: onOpenWorktreeHandoff,
                onOpenContextOccupancy: onOpenContextOccupancy,
                onForkConversation: onForkConversation,
                onCompactContext: onCompactContext,
                precomputedContext: ctx
            )
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            let clamped = max(Self.defaultBarHeight, proxy.size.height)
                            if abs(clamped - measuredBarHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { measuredBarHeight = clamped }
                            }
                            onHeaderHeightChange(clamped)
                        }
                        .onChange(of: proxy.size.height) { height in
                            let clamped = max(Self.defaultBarHeight, height)
                            if abs(clamped - measuredBarHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { measuredBarHeight = clamped }
                            }
                            onHeaderHeightChange(clamped)
                        }
                }
            }
            .animation(nil, value: store.selectedAgentId)
        }
    }
}

// MARK: - Unified Floating Workspace Top Bar (44pt + 6pt×2 = 56pt, Circular Liquid Glass / UltraThinMaterial)

private struct WorkspaceHeaderBackdropVeil: View {
    let topSafeAreaInset: CGFloat
    let headerHeight: CGFloat
    @Environment(\.orbitStageDockMetrics) private var dockMetrics
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let hasPinnedChrome = (dockMetrics?.topChromeHeight ?? 0) > 0.5
        VStack(spacing: 0) {
            if topSafeAreaInset > 0 {
                palette.canvas
                    .frame(height: topSafeAreaInset)
            }
            if hasPinnedChrome {
                // Keep flush behind `WorkspaceTopBar` so `WorkspacePeerStripView` / `findInChatBar` /
                // `personalAgentAwayBanner` are never fogged; `StreamStageView` renders the feather beneath them.
                palette.canvas
                    .frame(height: headerHeight)
            } else {
                OrbitHeaderVeil(height: headerHeight + 24)
            }
        }
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct WorkspaceTopBar: View {
    @ObservedObject var store: OrbitIosStore
    let showSidebarButton: Bool
    var isSidebarVisible: Bool = false
    var isSplitLayout: Bool = false
    let canShowInlineInspector: Bool
    var isWideBriefingLayout: Bool = false
    var isBriefingRailVisible: Bool = false
    var headerLeadingOcclusionInset: CGFloat = 0
    var headerTrailingOcclusionInset: CGFloat = 0
    var isCompactingContext: Bool = false
    var isForkingConversation: Bool = false
    let onToggleSidebar: () -> Void
    var onToggleBriefingRail: () -> Void = {}
    var onTriggerOverviewOrBriefing: () -> Void = {}
    var onOpenWorkspaceScripts: (String, String, String) -> Void = { _, _, _ in }
    var onOpenWorktreeHandoff: (String?, String) -> Void = { _, _ in }
    var onOpenContextOccupancy: () -> Void = {}
    var onForkConversation: (String, String, Bool) -> Void = { _, _, _ in }
    var onCompactContext: (String, String) -> Void = { _, _ in }
    fileprivate var precomputedContext: WorkspaceHeaderContext? = nil

    @Environment(\.orbitPalette) private var palette

    init(
        store: OrbitIosStore,
        showSidebarButton: Bool,
        isSidebarVisible: Bool = false,
        isSplitLayout: Bool = false,
        canShowInlineInspector: Bool,
        isWideBriefingLayout: Bool = false,
        isBriefingRailVisible: Bool = false,
        headerLeadingOcclusionInset: CGFloat = 0,
        headerTrailingOcclusionInset: CGFloat = 0,
        isCompactingContext: Bool = false,
        isForkingConversation: Bool = false,
        onToggleSidebar: @escaping () -> Void,
        onToggleBriefingRail: @escaping () -> Void = {},
        onTriggerOverviewOrBriefing: @escaping () -> Void = {},
        onOpenWorkspaceScripts: @escaping (String, String, String) -> Void = { _, _, _ in },
        onOpenWorktreeHandoff: @escaping (String?, String) -> Void = { _, _ in },
        onOpenContextOccupancy: @escaping () -> Void = {},
        onForkConversation: @escaping (String, String, Bool) -> Void = { _, _, _ in },
        onCompactContext: @escaping (String, String) -> Void = { _, _ in }
    ) {
        self._store = ObservedObject(wrappedValue: store)
        self.showSidebarButton = showSidebarButton
        self.isSidebarVisible = isSidebarVisible
        self.isSplitLayout = isSplitLayout
        self.canShowInlineInspector = canShowInlineInspector
        self.isWideBriefingLayout = isWideBriefingLayout
        self.isBriefingRailVisible = isBriefingRailVisible
        self.headerLeadingOcclusionInset = headerLeadingOcclusionInset
        self.headerTrailingOcclusionInset = headerTrailingOcclusionInset
        self.isCompactingContext = isCompactingContext
        self.isForkingConversation = isForkingConversation
        self.onToggleSidebar = onToggleSidebar
        self.onToggleBriefingRail = onToggleBriefingRail
        self.onTriggerOverviewOrBriefing = onTriggerOverviewOrBriefing
        self.onOpenWorkspaceScripts = onOpenWorkspaceScripts
        self.onOpenWorktreeHandoff = onOpenWorktreeHandoff
        self.onOpenContextOccupancy = onOpenContextOccupancy
        self.onForkConversation = onForkConversation
        self.onCompactContext = onCompactContext
        self.precomputedContext = nil
    }

    fileprivate init(
        store: OrbitIosStore,
        showSidebarButton: Bool,
        isSidebarVisible: Bool = false,
        isSplitLayout: Bool = false,
        canShowInlineInspector: Bool,
        isWideBriefingLayout: Bool = false,
        isBriefingRailVisible: Bool = false,
        headerLeadingOcclusionInset: CGFloat = 0,
        headerTrailingOcclusionInset: CGFloat = 0,
        isCompactingContext: Bool = false,
        isForkingConversation: Bool = false,
        onToggleSidebar: @escaping () -> Void,
        onToggleBriefingRail: @escaping () -> Void = {},
        onTriggerOverviewOrBriefing: @escaping () -> Void = {},
        onOpenWorkspaceScripts: @escaping (String, String, String) -> Void = { _, _, _ in },
        onOpenWorktreeHandoff: @escaping (String?, String) -> Void = { _, _ in },
        onOpenContextOccupancy: @escaping () -> Void = {},
        onForkConversation: @escaping (String, String, Bool) -> Void = { _, _, _ in },
        onCompactContext: @escaping (String, String) -> Void = { _, _ in },
        precomputedContext: WorkspaceHeaderContext
    ) {
        self._store = ObservedObject(wrappedValue: store)
        self.showSidebarButton = showSidebarButton
        self.isSidebarVisible = isSidebarVisible
        self.isSplitLayout = isSplitLayout
        self.canShowInlineInspector = canShowInlineInspector
        self.isWideBriefingLayout = isWideBriefingLayout
        self.isBriefingRailVisible = isBriefingRailVisible
        self.headerLeadingOcclusionInset = headerLeadingOcclusionInset
        self.headerTrailingOcclusionInset = headerTrailingOcclusionInset
        self.isCompactingContext = isCompactingContext
        self.isForkingConversation = isForkingConversation
        self.onToggleSidebar = onToggleSidebar
        self.onToggleBriefingRail = onToggleBriefingRail
        self.onTriggerOverviewOrBriefing = onTriggerOverviewOrBriefing
        self.onOpenWorkspaceScripts = onOpenWorkspaceScripts
        self.onOpenWorktreeHandoff = onOpenWorktreeHandoff
        self.onOpenContextOccupancy = onOpenContextOccupancy
        self.onForkConversation = onForkConversation
        self.onCompactContext = onCompactContext
        self.precomputedContext = precomputedContext
    }

    var body: some View {
        let ctx = precomputedContext ?? WorkspaceHeaderContext(
            store: store,
            canShowInlineInspector: canShowInlineInspector
        )
        // 44pt hit targets hold 40pt circles (2pt side inset), so 14pt horizontal padding aligns circles to 16pt (OrbitSpacing.lg).
        let chromeEdgePadding = OrbitSpacing.lg - ((OrbitSpacing.hitTarget - OrbitSpacing.chromeCircleSize) * 0.5)

        OrbitGlassContainer(spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.xs) {
                if ctx.model.showsLeadingBack {
                    OrbitFloatingChromeButton(
                        systemName: "chevron.left",
                        accessibilityLabel: OrbitL10n.tr("Back to Parent Session")
                    ) {
                        ctx.navigateBackToParent()
                    }
                } else if showSidebarButton {
                    let pendingApprovals = !isSidebarVisible ? store.totalPendingApprovals : 0
                    let sidebarLabel: String = isSplitLayout
                        ? (isSidebarVisible ? OrbitL10n.tr("Collapse Sidebar") : OrbitL10n.tr("Expand Sidebar"))
                        : (isSidebarVisible ? OrbitL10n.tr("Close Sidebar") : OrbitL10n.tr("Open Sidebar"))
                    OrbitFloatingChromeButton(
                        systemName: "sidebar.left",
                        accessibilityLabel: sidebarLabel,
                        isActive: false,
                        badgeColor: pendingApprovals > 0 ? palette.warning : nil,
                        action: onToggleSidebar
                    )
                    .accessibilityIdentifier("Toggle Fleet Sidebar")
                    .accessibilityValue(
                        pendingApprovals > 0
                            ? OrbitL10n.fmt(
                                pendingApprovals == 1 ? "%d pending approval" : "%d pending approvals",
                                pendingApprovals
                            )
                            : ""
                    )
                }

                if ctx.model.mode != .draft {
                    WorkspaceHeaderTitleTrigger(
                        ctx: ctx,
                        onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                        onOpenWorktreeHandoff: onOpenWorktreeHandoff
                    )
                }

                Spacer(minLength: OrbitSpacing.xs)

                if store.hosts.isEmpty {
                    if !isSidebarVisible {
                        OrbitFloatingChromeButton(
                            systemName: "gearshape",
                            accessibilityLabel: OrbitL10n.tr("Settings")
                        ) {
                            OrbitHaptics.trigger(.selection)
                            store.presentSheetSafely(.settings)
                        }
                    }
                } else {
                    if ctx.model.showsOverviewButton {
                        let isBriefingActive = ctx.model.mode == .personalAgent
                            && isWideBriefingLayout
                            && isBriefingRailVisible
                        let isOverviewPanelVisible = isBriefingActive
                            || (ctx.model.mode != .personalAgent
                                && canShowInlineInspector
                                && store.isPadDiffInspectorVisible
                                && store.padInspectorTab == .overview)
                        let dotColor = ctx.overviewDotColor(
                            palette: palette,
                            isOverviewVisible: isOverviewPanelVisible
                        )
                        OrbitFloatingChromeButton(
                            systemName: "list.bullet.rectangle",
                            accessibilityLabel: ctx.model.mode == .personalAgent
                                ? OrbitL10n.tr("Personal Agent Briefing")
                                : OrbitL10n.tr("Session Overview"),
                            isActive: isOverviewPanelVisible,
                            badgeColor: dotColor,
                            action: onTriggerOverviewOrBriefing
                        )
                        .accessibilityValue(ctx.overviewBadgeAccessibilityValue(isOverviewVisible: isOverviewPanelVisible))
                    }

                    // Suppress `•••` on Global Overview & Personal Agent Setup (no menu actions); NO badge dot on `•••`!
                    if ctx.model.mode != .overview && ctx.model.mode != .paSetup {
                        Menu {
                            workspaceHeaderMoreMenuItems(
                                store: store,
                                palette: palette,
                                canShowInlineInspector: canShowInlineInspector,
                                ctx: ctx,
                                isWideBriefingLayout: isWideBriefingLayout,
                                isBriefingRailVisible: isBriefingRailVisible,
                                isCompactingContext: isCompactingContext,
                                isForkingConversation: isForkingConversation,
                                onToggleBriefingRail: onToggleBriefingRail,
                                onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                                onOpenWorktreeHandoff: onOpenWorktreeHandoff,
                                onOpenContextOccupancy: onOpenContextOccupancy,
                                onForkConversation: onForkConversation,
                                onCompactContext: onCompactContext
                            )
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(OrbitTypography.icon)
                                .imageScale(.medium)
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: OrbitSpacing.chromeCircleSize, height: OrbitSpacing.chromeCircleSize)
                                .orbitGlassSurface(
                                    in: Circle(),
                                    interactive: true,
                                    fallbackFill: palette.elevated,
                                    fallbackBorder: palette.hairline,
                                    fallbackShadowOpacity: palette.isDark ? 0.18 : 0.06
                                )
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(OrbitL10n.tr("More Actions"))
                        .accessibilityIdentifier("More Actions")
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                if let agent = ctx.activeAgent, !agent.isPersonalRouter {
                                    store.refreshContextOccupancy(force: false)
                                }
                            }
                        )
                    }
                }
            }
        }
        .padding(.leading, chromeEdgePadding + headerLeadingOcclusionInset)
        .padding(.trailing, chromeEdgePadding + headerTrailingOcclusionInset)
        .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
        .frame(minHeight: OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

// MARK: - iPad 3rd-Column Multi-Tab Inspector (Overview / Diff / Board / Files / Side Q&A)

private struct PadMultiTabInspectorView: View {
    @ObservedObject var store: OrbitIosStore
    var trailingOcclusionInset: CGFloat = 0
    @Environment(\.orbitPalette) private var palette
    @State private var inspectorDockMetrics = OrbitStageDockMetrics()

    private var availableTabs: [OrbitPadInspectorTab] {
        var tabs: [OrbitPadInspectorTab] = [.overview, .diff]
        if let ws = store.activeWorkspace, ws.isCurated || store.activeWorkspacePeers.count > 1 {
            tabs.append(.board)
        }
        tabs.append(.files)
        tabs.append(.sideQuestion)
        if store.inlineSubagentInspectorTarget != nil {
            tabs.append(.subagent)
        }
        return tabs
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(availableTabs) { tab in
                                let selected = store.padInspectorTab == tab
                                Button {
                                    store.hapticLight()
                                    store.padInspectorTab = tab
                                    store.syncSidePanelScopeOpenTab(
                                        tab,
                                        title: tab == .subagent ? store.inlineSubagentInspectorTarget?.title : nil,
                                        targetId: tab == .subagent ? store.inlineSubagentInspectorTarget?.id : nil
                                    )
                                    if tab == .diff {
                                        store.refreshGitReview()
                                    } else if tab == .files && store.workspaceFilesList.isEmpty {
                                        store.refreshWorkspaceFiles()
                                    } else if tab == .board, let wsId = store.activeWorkspace?.workspaceId {
                                        store.fetchWorkspaceBoardAndEvents(wsId)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: tab.systemImage)
                                            .font(.system(size: 11, weight: .medium))
                                        Text(
                                            tab == .subagent
                                                ? (store.inlineSubagentInspectorTarget?.title ?? OrbitL10n.tr(tab.label))
                                                : OrbitL10n.tr(tab.label)
                                        )
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .foregroundStyle(selected ? palette.primary : palette.fgMuted)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .background(
                                        selected ? palette.primary.opacity(0.14) : Color.clear,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(selected ? palette.primary.opacity(0.35) : Color.clear, lineWidth: 0.75)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(tab)
                            }
                        }
                    }
                    .onAppear {
                        DispatchQueue.main.async {
                            proxy.scrollTo(store.padInspectorTab, anchor: .center)
                        }
                    }
                    .onChange(of: store.padInspectorTab) { _, nextTab in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(nextTab, anchor: .center)
                        }
                    }
                }

                Button {
                    store.hapticLight()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                        store.closeInlineInspector()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Close Inspector"))
            }
            .padding(.leading, OrbitSpacing.sm)
            .padding(.trailing, OrbitSpacing.sm + trailingOcclusionInset)
            .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
            .frame(minHeight: OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2)
            .background(palette.drawer)

            OrbitHairline()

            switch store.padInspectorTab {
            case .overview:
                SessionOverviewPanel(store: store)
            case .diff:
                GitDiffInspectorView(store: store)
            case .board:
                if let wsId = store.activeWorkspace?.workspaceId {
                    WorkspaceBoardPanel(store: store, workspaceId: wsId)
                } else {
                    SessionOverviewPanel(store: store)
                }
            case .files:
                WorkspaceFilesPanel(store: store, initialPath: store.activeWorkspaceFilePath)
            case .sideQuestion:
                SideQuestionPanel(store: store)
            case .subagent:
                if let target = store.inlineSubagentInspectorTarget {
                    SubagentInspectorSheet(
                        store: store,
                        target: target,
                        isInlinePane: true,
                        onClose: {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                                store.sidePanelScopeStore.closeTab(id: "subagent:\(target.id)")
                                store.inlineSubagentInspectorTarget = nil
                                store.padInspectorTab = .overview
                            }
                        }
                    )
                } else {
                    SessionOverviewPanel(store: store)
                }
            }
        }
        .environment(\.orbitStageDockMetrics, inspectorDockMetrics)
        .background(palette.drawer)
        .onChange(of: availableTabs) { _, tabs in
            if !tabs.contains(store.padInspectorTab) {
                store.padInspectorTab = .overview
            }
        }
    }
}

private struct OrbitRenameAlertModifier: ViewModifier {
    @ObservedObject var store: OrbitIosStore
    let isEnabled: Bool
    let onCommit: (OrbitRenameTarget, String, String) -> Void

    @State private var editingTarget: OrbitRenameTarget?
    @State private var primaryField = ""
    @State private var secondaryField = ""

    private var requestedTarget: OrbitRenameTarget? {
        isEnabled ? store.renameTarget : nil
    }

    private var title: String {
        switch editingTarget {
        case .agent: return OrbitL10n.tr("Rename Conversation")
        case .workspace: return OrbitL10n.tr("Rename Workspace")
        case .project: return OrbitL10n.tr("Rename Project")
        case nil: return OrbitL10n.tr("Rename")
        }
    }

    func body(content: Content) -> some View {
        content
            .onAppear { prepareFields(for: requestedTarget) }
            .onChange(of: requestedTarget, perform: prepareFields)
            .alert(
                title,
                isPresented: Binding(
                    get: { editingTarget != nil && editingTarget == requestedTarget },
                    set: { if !$0 { clearRequest() } }
                )
            ) {
                TextField(OrbitL10n.tr("Title"), text: $primaryField)
                if case .agent = editingTarget {
                    TextField(OrbitL10n.tr("Peer @handle (optional)"), text: $secondaryField)
                }
                Button(OrbitL10n.tr("Save")) {
                    if let target = editingTarget {
                        onCommit(target, primaryField, secondaryField)
                    }
                    clearRequest()
                }
                if case let .agent(hid, aid, _, _) = editingTarget {
                    Button(OrbitL10n.tr("Reset to Auto-Title")) {
                        store.resetAgentToAutoTitle(hostId: hid, agentId: aid)
                        clearRequest()
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel, action: clearRequest)
            } message: {
                if case .agent = editingTarget {
                    Text(OrbitL10n.tr("Title appears in the sidebar; optional @handle labels peer tabs."))
                } else {
                    Text(OrbitL10n.tr("Enter a new display name."))
                }
            }
    }

    private func prepareFields(for target: OrbitRenameTarget?) {
        switch target {
        case let .agent(_, _, title, handle):
            primaryField = title
            secondaryField = handle ?? ""
        case let .workspace(_, _, title), let .project(_, _, title):
            primaryField = title
            secondaryField = ""
        case nil:
            break
        }
        editingTarget = target
    }

    private func clearRequest() {
        if let editingTarget, editingTarget == requestedTarget {
            store.renameTarget = nil
        }
    }
}

// MARK: - Wide iPad Persistent 304pt Personal Agent Briefing Rail (H-07, H-08)

private struct PersonalAgentBriefingRailView: View {
    @ObservedObject var store: OrbitIosStore
    var dismissOnNavigate: Bool = false
    let onClose: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var briefing: FfiPersonalAgentBriefing? = nil
    @State private var activityEntries: [FfiPersonalAgentActivityEntry] = []
    @State private var isLoading: Bool = false
    @State private var awayBannerDismissed: Bool = false
    @State private var collapsedNeedsYou: Bool = false
    @State private var collapsedInProgress: Bool = false
    @State private var collapsedWaiting: Bool = false
    @State private var collapsedCompleted: Bool = false
    @State private var collapsedHandled: Bool = false
    @State private var collapsedHosts: Bool = false
    @State private var showAllInProgress: Bool = false
    @State private var showAllWaiting: Bool = false
    @State private var showAllCompleted: Bool = false
    @State private var showAllActivity: Bool = false
    @State private var expandedActivityKeys: Set<String> = []
    @State private var confirmBatchApprove: Bool = false
    @State private var isBatchApproving: Bool = false
    @State private var isArchivingDone: Bool = false

    private static let defaultVisibleWorkers = 5
    private static let defaultVisibleWaiting = 3
    private static let defaultVisibleActivity = 5

    private var refreshKey: String {
        let agents = store.currentHostDetail?.agents ?? []
        let runningCount = agents.reduce(0) { $0 + ($1.isRunning ? 1 : 0) }
        let awaitingCount = agents.reduce(0) { $0 + ($1.isAwaitingPermission ? 1 : 0) }
        let archivedCount = store.currentHostDetail?.archivedAgents.count ?? 0
        let onlineHosts = store.hosts.reduce(0) { count, host in
            switch host.connectionState {
            case .onlineDirect, .onlineRelay: return count + 1
            case .connectingDirect, .connectingRelay, .disconnected: return count
            }
        }
        return "\(store.selectedHostId ?? "")|\(store.selectedAgentId ?? "")|\(primaryRouterHostId ?? "")|\(store.totalPendingApprovals)|\(store.hosts.count)|\(onlineHosts)|\(agents.count)|\(runningCount)|\(awaitingCount)|\(archivedCount)"
    }

    private var primaryRouterHostId: String? {
        store.primaryRouterCandidate?.hostId
            ?? store.routerHostCandidates.first(where: { $0.routerEnabled })?.hostId
            ?? store.selectedHostId
    }

    private var needsYouItems: [FfiBriefingDecision] {
        briefing?.needsYou ?? []
    }

    private var batchEligibleItems: [FfiBriefingDecision] {
        needsYouItems.filter { item in
            item.batchEligible
                && !item.humanOnly
                && item.kind == .permission
                && !(item.requestId ?? "").isEmpty
        }
    }

    private var allWorkers: [FfiBriefingWorker] {
        guard let b = briefing else { return [] }
        var seen = Set<String>()
        var list: [FfiBriefingWorker] = []
        func appendIfNew(_ worker: FfiBriefingWorker) {
            let key = "\(worker.hostId)::\(worker.agentId)"
            if seen.insert(key).inserted {
                list.append(worker)
            }
        }
        for mission in b.missions {
            appendIfNew(mission.root)
            for child in mission.workers {
                appendIfNew(child)
            }
        }
        for other in b.otherActive {
            appendIfNew(other)
        }
        return list
    }

    private var inProgressWorkers: [FfiBriefingWorker] {
        allWorkers.filter { $0.state == .running || $0.state == .awaiting }
    }

    private var completedWorkers: [FfiBriefingWorker] {
        allWorkers.filter { $0.state == .done || $0.state == .idle || $0.state == .error }
    }

    private var waitingItems: [FfiBriefingWaitItem] {
        briefing?.waiting ?? []
    }

    private var hostItems: [FfiBriefingHost] {
        briefing?.hosts ?? []
    }

    private var avatarAssignments: [String: OrbitSubagentAvatarAsset] {
        var seeds: [String] = []
        var seen = Set<String>()
        func add(_ id: String) {
            if seen.insert(id).inserted {
                seeds.append(id)
            }
        }
        for item in needsYouItems { add(item.agentId) }
        for worker in allWorkers { add(worker.agentId) }
        return OrbitSubagentAvatarRoster.assign(seeds: seeds)
    }

    private var hasAnyWorkSection: Bool {
        !needsYouItems.isEmpty
            || !inProgressWorkers.isEmpty
            || !waitingItems.isEmpty
            || !completedWorkers.isEmpty
            || !activityEntries.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            OrbitHairline()
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    awayBanner
                    needsYouSection
                    inProgressSection
                    waitingSection
                    completedSection
                    handledForYouSection

                    if !hasAnyWorkSection && hostItems.count <= 1 && !isLoading {
                        Text(OrbitL10n.tr("All quiet"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, OrbitSpacing.xl)
                    }

                    hostsSection
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.md)
            }
            .refreshable {
                await loadBriefing(showSpinner: false)
            }
        }
        .background(palette.canvas)
        .task(id: refreshKey) {
            if briefing != nil {
                do {
                    try await Task.sleep(nanoseconds: 180_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
            }
            await loadBriefing(showSpinner: briefing == nil)
        }
        .alert(
            OrbitL10n.fmt("Approve %d low-risk requests?", batchEligibleItems.count),
            isPresented: $confirmBatchApprove
        ) {
            Button(OrbitL10n.tr("Approve All")) {
                executeBatchApprove()
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Plans and high-risk actions always require individual review."))
        }
    }

    private var headerBar: some View {
        HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: "sparkles")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Text(OrbitL10n.tr("Briefing"))
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if isLoading {
                OrbitSpinnerRingView(color: palette.fgMuted, size: 12)
                    .padding(.trailing, 4)
            }

            Button {
                OrbitHaptics.trigger(.selection)
                Task { await loadBriefing(showSpinner: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Refresh Briefing"))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 32, height: 32)
                    .background(palette.subtleFill, in: Circle())
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Hide Briefing"))
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, OrbitSpacing.xs)
        .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
        .frame(minHeight: OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2)
        .background(palette.canvas)
    }

    @ViewBuilder
    private var awayBanner: some View {
        if let since = briefing?.sinceLastVisit,
           !awayBannerDismissed,
           (since.completed > 0 || since.autoHandled > 0) {
            let summary: String = {
                if since.completed > 0 && since.autoHandled > 0 {
                    return OrbitL10n.fmt("%d completed · %d auto-handled", Int(since.completed), Int(since.autoHandled))
                } else if since.completed > 0 {
                    return OrbitL10n.fmt("%d completed while away", Int(since.completed))
                } else {
                    return OrbitL10n.fmt("%d auto-handled while away", Int(since.autoHandled))
                }
            }()

            HStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)

                Text(summary)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                Button {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        awayBannerDismissed = true
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Dismiss"))
            }
            .padding(.horizontal, OrbitSpacing.sm + 2)
            .padding(.vertical, OrbitSpacing.sm)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - Section 1: Needs You

    @ViewBuilder
    private var needsYouSection: some View {
        if !needsYouItems.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)

                    Text(OrbitL10n.tr("Needs You"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)

                    Text("\(needsYouItems.count)")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.warning.opacity(0.85))

                    Spacer(minLength: 4)

                    if !batchEligibleItems.isEmpty {
                        Button {
                            OrbitHaptics.trigger(.action)
                            confirmBatchApprove = true
                        } label: {
                            Text(OrbitL10n.fmt("Approve %d", batchEligibleItems.count))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.onPrimary)
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(palette.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBatchApproving)
                    }

                    sectionCollapseButton(collapsed: $collapsedNeedsYou)
                }

                if !collapsedNeedsYou {
                    let avatars = avatarAssignments
                    VStack(spacing: OrbitSpacing.sm) {
                        ForEach(needsYouItems, id: \.key) { decision in
                            briefingDecisionCard(decision, avatar: avatars[decision.agentId])
                        }
                    }
                }
            }
        }
    }

    private func briefingDecisionCard(
        _ decision: FfiBriefingDecision,
        avatar: OrbitSubagentAvatarAsset?
    ) -> some View {
        let isDanger = decision.kind == .error
            || decision.riskLevel?.lowercased() == "high"
            || decision.riskLevel?.lowercased() == "critical"
        let liveAgent = resolveLiveAgent(hostId: decision.hostId, agentId: decision.agentId)
        let catalogs = store.detail(forHostId: decision.hostId)?.providerCatalogs ?? []
        let modelLabel = OrbitFormatters.compactAgentModelLabel(agent: liveAgent, catalogs: catalogs)
        let effortLabel = liveAgent?.effort.map(OrbitFormatters.compactEffortLabel)
        let statusLabel: String = {
            switch decision.kind {
            case .plan: return OrbitL10n.tr("Plan Review")
            case .error: return OrbitL10n.tr("Error")
            case .permission, .awaiting: return OrbitL10n.tr("Approval required")
            }
        }()

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Button {
                openSession(hostId: decision.hostId, agentId: decision.agentId)
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    CachedSubagentAvatarView(
                        seed: decision.agentId,
                        size: 24,
                        assetOverride: avatar,
                        statusDotColor: isDanger ? palette.danger : palette.warning
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(decision.agentTitle.isEmpty ? decision.agentId : decision.agentTitle)
                                .font(OrbitTypography.rowTitle(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            let elapsed = OrbitFormatters.briefingElapsedLabel(timestampMs: decision.updatedAtMs)
                            if !elapsed.isEmpty {
                                Text(elapsed)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgFaint)
                                    .fixedSize()
                            }
                        }

                        OrbitAgentMetaLineView(
                            provider: liveAgent?.provider ?? .claudeCode,
                            modelLabel: modelLabel,
                            effortLabel: effortLabel,
                            fallbackLabel: liveAgent.map(OrbitFormatters.agentFallbackProviderLabel) ?? OrbitL10n.tr("Agent"),
                            statusText: statusLabel,
                            statusColor: isDanger ? palette.danger : palette.warning,
                            statusEmphasis: true,
                            secondaryMeta: hostItems.count > 1
                                ? OrbitFormatters.compactHostLabel(
                                    hostId: decision.hostId,
                                    displayName: decision.hostName,
                                    in: store.hosts
                                )
                                : nil
                        )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !decision.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(decision.summary.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(2)
            }

            if let rec = decision.routerRecommendation {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            rec.decision.lowercased() == "deny"
                                ? OrbitL10n.tr("PA recommends Deny")
                                : OrbitL10n.tr("PA recommends Allow")
                        )
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(rec.decision.lowercased() == "deny" ? palette.danger : palette.direct)

                        if !rec.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(rec.reason.trimmingCharacters(in: .whitespacesAndNewlines))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(OrbitSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)

                if decision.kind == .permission, let reqId = decision.requestId, !reqId.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.warning)
                        store.resolveChildPermission(
                            childHostId: decision.hostId,
                            childAgentId: decision.agentId,
                            requestId: reqId,
                            decision: "deny"
                        )
                        Task { await loadBriefing(showSpinner: false) }
                    } label: {
                        Text(OrbitL10n.tr("Deny"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(palette.danger.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        OrbitHaptics.trigger(.success)
                        store.resolveChildPermission(
                            childHostId: decision.hostId,
                            childAgentId: decision.agentId,
                            requestId: reqId,
                            decision: "allow"
                        )
                        Task { await loadBriefing(showSpinner: false) }
                    } label: {
                        Text(OrbitL10n.tr("Allow"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(palette.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    openSession(hostId: decision.hostId, agentId: decision.agentId)
                } label: {
                    Text(decision.kind == .plan ? OrbitL10n.tr("Review") : OrbitL10n.tr("View"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(
            cornerRadius: 12,
            borderColor: (isDanger ? palette.danger : palette.warning).opacity(0.45),
            borderWidth: 0.75
        )
    }

    // MARK: - Section 2: In Progress

    @ViewBuilder
    private var inProgressSection: some View {
        if !inProgressWorkers.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    if collapsedInProgress {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 11)
                    }

                    Text(OrbitL10n.tr("In Progress"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(inProgressWorkers.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    sectionCollapseButton(collapsed: $collapsedInProgress)
                }

                if !collapsedInProgress {
                    let avatars = avatarAssignments
                    let visible = showAllInProgress
                        ? inProgressWorkers
                        : Array(inProgressWorkers.prefix(Self.defaultVisibleWorkers))
                    VStack(spacing: 2) {
                        ForEach(visible, id: \.self) { worker in
                            briefingWorkerRow(worker, avatar: avatars[worker.agentId])
                        }
                        if inProgressWorkers.count > Self.defaultVisibleWorkers {
                            showMoreToggle(
                                expanded: $showAllInProgress,
                                hiddenCount: inProgressWorkers.count - Self.defaultVisibleWorkers
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 3: Waiting

    @ViewBuilder
    private var waitingSection: some View {
        if !waitingItems.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Image(systemName: "alarm")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.accentSky)

                    Text(OrbitL10n.tr("Waiting"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(waitingItems.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    sectionCollapseButton(collapsed: $collapsedWaiting)
                }

                if !collapsedWaiting {
                    let visible = showAllWaiting
                        ? waitingItems
                        : Array(waitingItems.prefix(Self.defaultVisibleWaiting))
                    VStack(spacing: 4) {
                        ForEach(visible, id: \.key) { item in
                            Button {
                                if let pa = briefing?.personalAgent,
                                   item.hostId == pa.hostId && item.agentId == pa.agentId {
                                    OrbitHaptics.trigger(.selection)
                                    store.presentSheetSafely(.automations)
                                } else {
                                    openSession(hostId: item.hostId, agentId: item.agentId)
                                }
                            } label: {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Image(systemName: waitIconName(item.kind))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(waitIconColor(item.kind))
                                        .frame(width: 16)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(item.title)
                                                .font(OrbitTypography.subhead(.medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)

                                            Spacer(minLength: 4)

                                            if let due = item.dueAtMs, due > 0 {
                                                Text(OrbitFormatters.waitCountdownLabel(dueAtMs: due))
                                                    .font(OrbitTypography.meta(.medium))
                                                    .foregroundStyle(palette.fgPrimary)
                                                    .fixedSize()
                                            }
                                        }

                                        if !item.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            Text(item.detail.trimmingCharacters(in: .whitespacesAndNewlines))
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(minHeight: 40)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        if waitingItems.count > Self.defaultVisibleWaiting {
                            showMoreToggle(
                                expanded: $showAllWaiting,
                                hiddenCount: waitingItems.count - Self.defaultVisibleWaiting
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 4: Completed

    @ViewBuilder
    private var completedSection: some View {
        if !completedWorkers.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Completed"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(completedWorkers.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    Button {
                        archiveCompletedWorkers()
                    } label: {
                        Text(OrbitL10n.tr("Archive Done"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(isArchivingDone)

                    sectionCollapseButton(collapsed: $collapsedCompleted)
                }

                if !collapsedCompleted {
                    let avatars = avatarAssignments
                    let visible = showAllCompleted
                        ? completedWorkers
                        : Array(completedWorkers.prefix(Self.defaultVisibleWorkers))
                    VStack(spacing: 2) {
                        ForEach(visible, id: \.self) { worker in
                            briefingWorkerRow(worker, avatar: avatars[worker.agentId])
                        }
                        if completedWorkers.count > Self.defaultVisibleWorkers {
                            showMoreToggle(
                                expanded: $showAllCompleted,
                                hiddenCount: completedWorkers.count - Self.defaultVisibleWorkers
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 5: Handled for You

    @ViewBuilder
    private var handledForYouSection: some View {
        if !activityEntries.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Handled for You"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Text("\(activityEntries.count)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgFaint)

                    Spacer(minLength: 4)

                    sectionCollapseButton(collapsed: $collapsedHandled)
                }

                if !collapsedHandled {
                    let visible = showAllActivity
                        ? activityEntries
                        : Array(activityEntries.prefix(Self.defaultVisibleActivity))
                    VStack(spacing: 4) {
                        ForEach(visible, id: \.self) { entry in
                            let entryKey = "\(entry.seq):\(entry.timestampMs)"
                            let isExpanded = expandedActivityKeys.contains(entryKey)
                            let isDenied = entry.decision.lowercased() == "deny"

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: isDenied ? "xmark" : "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(isDenied ? palette.danger : palette.direct)
                                        .padding(.top, 3)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(entry.agentTitle)
                                                .font(OrbitTypography.subhead(.medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)

                                            Spacer(minLength: 4)

                                            Text(OrbitFormatters.briefingElapsedLabel(timestampMs: entry.timestampMs))
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgFaint)
                                                .fixedSize()
                                        }

                                        Text(entry.summary)
                                            .font(OrbitTypography.meta(.regular))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)

                                        HStack(spacing: 4) {
                                            Text(isDenied ? OrbitL10n.tr("Denied") : OrbitL10n.tr("Allowed"))
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(isDenied ? palette.danger : palette.direct)
                                            Text("·")
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgFaint)
                                            Text(actorDisplayLabel(entry.actor))
                                                .font(OrbitTypography.meta(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }

                                    if let targetAgentId = entry.agentId, !targetAgentId.isEmpty {
                                        Button {
                                            let targetHost = (entry.hostId?.isEmpty == false ? entry.hostId : nil)
                                                ?? primaryRouterHostId
                                                ?? store.selectedHostId
                                                ?? ""
                                            if !targetHost.isEmpty {
                                                openSession(hostId: targetHost, agentId: targetAgentId)
                                            }
                                        } label: {
                                            Image(systemName: "arrow.up.right")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(palette.fgMuted)
                                                .frame(width: 24, height: 24)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    guard !entry.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                        return
                                    }
                                    OrbitHaptics.trigger(.selection)
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                        if isExpanded {
                                            expandedActivityKeys.remove(entryKey)
                                        } else {
                                            expandedActivityKeys.insert(entryKey)
                                        }
                                    }
                                }

                                if isExpanded && !entry.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(entry.reason.trimmingCharacters(in: .whitespacesAndNewlines))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.leading, 16)
                                        .transition(.orbitDisclosure(reduceMotion: reduceMotion))
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                isExpanded ? palette.recessed : Color.clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                        }

                        if activityEntries.count > Self.defaultVisibleActivity {
                            showMoreToggle(
                                expanded: $showAllActivity,
                                hiddenCount: activityEntries.count - Self.defaultVisibleActivity
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 6: Hosts (multi-host only)

    @ViewBuilder
    private var hostsSection: some View {
        if hostItems.count > 1 {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Hosts"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)

                    Spacer(minLength: 4)

                    if let counts = briefing?.counts {
                        Text("\(counts.hostsOnline)/\(counts.hostsTotal)")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                    }

                    sectionCollapseButton(collapsed: $collapsedHosts)
                }

                if !collapsedHosts {
                    OrbitFlowLayout(spacing: 6, rowSpacing: 6, alignment: .leading) {
                        ForEach(hostItems, id: \.hostId) { host in
                            Button {
                                OrbitHaptics.trigger(.selection)
                                store.selectHost(host.hostId)
                                if dismissOnNavigate { onClose() }
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(host.online ? palette.direct : palette.fgMuted)
                                        .frame(width: 6, height: 6)
                                    Text(
                                        OrbitFormatters.compactHostLabel(
                                            hostId: host.hostId,
                                            displayName: host.name,
                                            in: store.hosts
                                        )
                                    )
                                        .font(OrbitTypography.meta(host.isPersonalAgentHost ? .medium : .regular))
                                        .foregroundStyle(host.isPersonalAgentHost ? palette.fgPrimary : palette.fgSecondary)
                                        .lineLimit(1)
                                    if host.isPersonalAgentHost {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    host.isPersonalAgentHost ? palette.recessed : palette.elevated,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Shared Row & Helper Builders

    private func briefingWorkerRow(
        _ worker: FfiBriefingWorker,
        avatar: OrbitSubagentAvatarAsset?
    ) -> some View {
        let liveAgent = resolveLiveAgent(hostId: worker.hostId, agentId: worker.agentId)
        let catalogs = store.detail(forHostId: worker.hostId)?.providerCatalogs ?? []
        let modelLabel = OrbitFormatters.compactAgentModelLabel(agent: liveAgent, catalogs: catalogs)
        let effortLabel = liveAgent?.effort.map(OrbitFormatters.compactEffortLabel)
        let dotColor: Color? = {
            switch worker.state {
            case .awaiting: return palette.warning
            case .error: return palette.danger
            case .running: return palette.direct
            case .done, .idle: return nil
            }
        }()
        let statusInfo: (String, Color, Bool) = {
            switch worker.state {
            case .running: return (OrbitL10n.tr("Working"), palette.fgMuted, false)
            case .awaiting: return (OrbitL10n.tr("Approval required"), palette.warning, true)
            case .error: return (OrbitL10n.tr("Failed"), palette.danger, true)
            case .done: return (OrbitL10n.tr("Finished"), palette.fgMuted, false)
            case .idle: return (OrbitL10n.tr("Idle"), palette.fgMuted, false)
            }
        }()
        let isSelected = !store.isDraftNewSession
            && store.selectedHostId == worker.hostId
            && store.selectedAgentId == worker.agentId

        return Button {
            openSession(hostId: worker.hostId, agentId: worker.agentId)
        } label: {
            HStack(spacing: OrbitSpacing.sm) {
                CachedSubagentAvatarView(
                    seed: worker.agentId,
                    size: 24,
                    assetOverride: avatar,
                    statusDotColor: dotColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(worker.title.isEmpty ? worker.agentId : worker.title)
                            .font(OrbitTypography.rowTitle(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        let elapsed = OrbitFormatters.briefingElapsedLabel(timestampMs: worker.updatedAtMs)
                        if !elapsed.isEmpty {
                            Text(elapsed)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgFaint)
                                .fixedSize()
                        }
                    }

                    OrbitAgentMetaLineView(
                        provider: liveAgent?.provider ?? worker.provider,
                        modelLabel: modelLabel,
                        effortLabel: effortLabel,
                        fallbackLabel: liveAgent.map(OrbitFormatters.agentFallbackProviderLabel)
                            ?? OrbitFormatters.providerShortLabel(worker.provider),
                        statusText: statusInfo.0,
                        statusColor: statusInfo.1,
                        statusEmphasis: statusInfo.2,
                        secondaryMeta: hostItems.count > 1
                            ? OrbitFormatters.compactHostLabel(
                                hostId: worker.hostId,
                                displayName: worker.hostName,
                                in: store.hosts
                            )
                            : nil
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionCollapseButton(collapsed: Binding<Bool>) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                collapsed.wrappedValue.toggle()
            }
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .rotationEffect(.degrees(collapsed.wrappedValue ? 0 : 90))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func showMoreToggle(expanded: Binding<Bool>, hiddenCount: Int) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                expanded.wrappedValue.toggle()
            }
        } label: {
            Text(
                expanded.wrappedValue
                    ? OrbitL10n.tr("Show less")
                    : OrbitL10n.fmt("Show %d more…", hiddenCount)
            )
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 8)
            .frame(height: 28, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func waitIconName(_ kind: FfiBriefingWaitKind) -> String {
        switch kind {
        case .timer: return "alarm"
        case .goal: return "target"
        case .background: return "clock"
        }
    }

    private func waitIconColor(_ kind: FfiBriefingWaitKind) -> Color {
        switch kind {
        case .goal: return palette.direct
        case .timer: return palette.accentSky
        case .background: return palette.fgMuted
        }
    }

    private func actorDisplayLabel(_ actor: String) -> String {
        switch actor {
        case "personal_agent": return OrbitL10n.tr("Personal Agent")
        case "guardian_tier1": return OrbitL10n.tr("Guardian")
        default: return OrbitL10n.tr("Rule")
        }
    }

    private func resolveLiveAgent(hostId: String, agentId: String) -> FfiAgentCard? {
        store.detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })
    }

    private func openSession(hostId: String, agentId: String) {
        OrbitHaptics.trigger(.selection)
        store.selectAgent(hostId: hostId, agentId: agentId)
        store.markAgentReadOnCore(hostId: hostId, agentId: agentId)
        if dismissOnNavigate {
            onClose()
        }
    }

    private func loadBriefing(showSpinner: Bool) async {
        if showSpinner {
            isLoading = true
        }
        let targetRouterHost = primaryRouterHostId
        let fetchedBriefing = await store.fetchPersonalAgentBriefing(primaryRouterHostId: targetRouterHost)
        guard !Task.isCancelled else {
            isLoading = false
            return
        }
        self.briefing = fetchedBriefing

        if let activityHost = fetchedBriefing?.personalAgent?.hostId ?? targetRouterHost,
           !activityHost.isEmpty {
            let outcome = await store.fetchPersonalAgentActivity(hostId: activityHost, limit: 30)
            guard !Task.isCancelled else {
                isLoading = false
                return
            }
            if case let .success(entries) = outcome {
                self.activityEntries = entries
            }
        }
        isLoading = false
    }

    private func archiveCompletedWorkers() {
        let targets = completedWorkers
        guard !targets.isEmpty, !isArchivingDone else { return }
        OrbitHaptics.trigger(.action)

        if targets.count == 1, let only = targets.first {
            isArchivingDone = true
            store.archiveSession(only.agentId, hostId: only.hostId)
            Task { @MainActor in
                defer { isArchivingDone = false }
                do {
                    try await Task.sleep(nanoseconds: 200_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await loadBriefing(showSpinner: false)
            }
            return
        }

        guard let coreRef = store.core else { return }
        isArchivingDone = true
        let pairs: [(hostId: String, agentId: String)] = targets.map { ($0.hostId, $0.agentId) }
        let affectedHosts = Set(targets.map(\.hostId))
        let selectedWasArchived = targets.contains {
            $0.hostId == store.selectedHostId && $0.agentId == store.selectedAgentId
        }

        Task { @MainActor in
            defer { isArchivingDone = false }
            await Task.detached(priority: .userInitiated) {
                for pair in pairs {
                    coreRef.archiveAgent(hostId: pair.hostId, agentId: pair.agentId)
                }
            }.value
            guard !Task.isCancelled else { return }
            if selectedWasArchived {
                store.startNewSessionDraft()
            }
            for hid in affectedHosts {
                store.reloadHostDetail(hid)
            }
            store.refreshSidebar()
            OrbitHaptics.trigger(.success)
            store.showToast(OrbitL10n.fmt("Archived %d sessions", pairs.count))
            await loadBriefing(showSpinner: false)
        }
    }

    private func executeBatchApprove() {
        let targets = batchEligibleItems
        guard !targets.isEmpty, !isBatchApproving else { return }
        isBatchApproving = true
        let grouped = Dictionary(grouping: targets, by: \.hostId)
        Task { @MainActor in
            defer { isBatchApproving = false }
            var totalResolved: UInt64 = 0
            for (hid, items) in grouped {
                let reqIds: [FfiPermissionRequestId] = items.compactMap { item in
                    guard let rid = item.requestId, !rid.isEmpty else { return nil }
                    return FfiPermissionRequestId(agentId: item.agentId, permissionRequestId: rid)
                }
                guard !reqIds.isEmpty else { continue }
                let outcome = await store.runScopedCoreRpc(hostId: hid) { core, resolvedHostId in
                    try core.resolvePermissionsBatch(hostId: resolvedHostId, items: reqIds, decision: "allow")
                }
                if case let .success(res) = outcome {
                    totalResolved += res.resolvedCount
                }
            }
            if totalResolved > 0 {
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.fmt("Approved %d", Int(totalResolved)))
            }
            await loadBriefing(showSpinner: false)
        }
    }
}
