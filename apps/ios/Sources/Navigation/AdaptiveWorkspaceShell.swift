import SwiftUI
import UIKit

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
    @State private var clearedStoreOnDismissStartPresentationId: UInt64?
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
        .onChange(of: storeSheetRequest) {
            syncIncomingStoreSheet()
        }
        .onChange(of: store.subagentInspectorTarget) {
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
                guard modal == nil, let presentationId, let closed = presentedModal,
                      closed.presentationId == presentationId else { return }
                dismissingPresentationId = presentationId
                clearPresentationBinding(for: closed)
                var clearedStore = false
                if let destination = closed.storeDestination, store.activeSheet == destination {
                    store.activeSheet = nil
                    clearedStore = true
                }
                if let target = closed.subagentInspectorTarget, store.subagentInspectorTarget == target {
                    store.subagentInspectorTarget = nil
                    clearedStore = true
                }
                if clearedStore {
                    clearedStoreOnDismissStartPresentationId = presentationId
                    lastStoreSheetRequest = ShellStoreSheetRequest(destination: store.activeSheet, pending: [])
                    lastSubagentInspectorTarget = store.subagentInspectorTarget
                }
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
            if store.activeSheet == .subagentsList || store.activeSheet == .sessionOverview {
                store.activeSheet = nil
            }
            if presentedModal?.subagentInspectorTarget != nil
                || presentedModal?.storeDestination == .subagentsList
                || presentedModal?.storeDestination == .sessionOverview {
                beginDismissal()
            }
            queuedModals.removeAll {
                $0.subagentInspectorTarget != nil
                    || $0.storeDestination == .subagentsList
                    || $0.storeDestination == .sessionOverview
            }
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
            let alreadyClearedOnStart = clearedStoreOnDismissStartPresentationId == closedPresentationId
            if alreadyClearedOnStart {
                clearedStoreOnDismissStartPresentationId = nil
            }
            if let next {
                presentImmediately(next)
            } else {
                if !alreadyClearedOnStart {
                    if let destination = closed.storeDestination, store.activeSheet == destination {
                        store.activeSheet = nil
                    }
                    if let target = closed.subagentInspectorTarget, store.subagentInspectorTarget == target {
                        store.subagentInspectorTarget = nil
                    }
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
        case let .transcriptExport(hostId, agentId):
            TranscriptExportSheet(store: store, hostId: hostId, agentId: agentId)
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
