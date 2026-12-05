import SwiftUI
import UIKit

private enum ShellPresentedModal: Identifiable, Equatable {
    case destination(OrbitSheetDestination, presentationId: UInt64)
    case workspaceScripts(hostId: String, workspaceId: String, title: String, presentationId: UInt64)
    case subagentInspector(OrbitSubagentInspectorTarget, presentationId: UInt64)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.destination(left, _), .destination(right, _)):
            return left == right
        case let (.workspaceScripts(leftHost, leftWorkspace, leftTitle, _),
                  .workspaceScripts(rightHost, rightWorkspace, rightTitle, _)):
            return leftHost == rightHost && leftWorkspace == rightWorkspace && leftTitle == rightTitle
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
        case let .subagentInspector(target, pid):
            return "subagent:\(target.id):\(pid)"
        }
    }

    var presentationId: UInt64 {
        switch self {
        case let .destination(_, pid): return pid
        case let .workspaceScripts(_, _, _, pid): return pid
        case let .subagentInspector(_, pid): return pid
        }
    }

    var isFullScreenCover: Bool {
        switch self {
        case .destination(.settings, _), .destination(.automations, _):
            return true
        default:
            return false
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

    private var appearanceMode: OrbitAppearanceMode {
        OrbitAppearanceMode.fromStorage(appearanceRaw)
    }

    var body: some View {
        let bottomSheetId = presentedModal?.isFullScreenCover == false ? presentedModal?.presentationId : nil
        let fullScreenId = presentedModal?.isFullScreenCover == true ? presentedModal?.presentationId : nil

        GeometryReader { geo in
            let width = geo.size.width
            let isSplitLayout = UIDevice.current.userInterfaceIdiom == .pad && width >= 700
            let isWideBriefingLayout = isSplitLayout && width >= 1024
            let sidebarOccupied: CGFloat = store.isPadSidebarCollapsed ? 0 : OrbitSpacing.sidebarWidth
            let canShowInlineInspector = isSplitLayout && ((width - sidebarOccupied) >= 780 || width >= 1024)

            ZStack(alignment: .top) {
                if isSplitLayout {
                    regularSplitShell(
                        canShowInlineInspector: canShowInlineInspector,
                        isWideBriefingLayout: isWideBriefingLayout
                    )
                } else {
                    compactDrawerShell(availableWidth: width)
                }

                toastAndErrorOverlay
            }
            .overlay {
                if let undo = store.pendingArchiveUndo {
                    ArchiveUndoPlacement(viewportHeight: geo.size.height) {
                        bottomArchiveUndoOverlay(undo)
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                store.updateContainerWidth(width)
                syncIncomingStoreSheet()
                syncIncomingSubagentInspector(store.subagentInspectorTarget)
                syncShellModalPresentationFlag()
            }
            .onChange(of: geo.size.width) { newWidth in
                store.updateContainerWidth(newWidth)
            }
            .onDisappear {
                if store.isShellModalPresented {
                    store.isShellModalPresented = false
                }
            }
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
                .presentationDetents([.large])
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
        case .workspaceScripts:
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

    private func compactActiveAgentContext(agentId: String) {
        let hostId = store.selectedHostId
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.compactAgentContextScoped(hostId: hostId, agentId: agentId)
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Compacting context…"))
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    private func forkActiveConversation(worktree: Bool) {
        guard let agentId = store.selectedAgentId,
              let hostId = store.selectedHostId else {
            return
        }
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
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
        case let .project(pid, _):
            if !title.isEmpty {
                store.renameProject(projectId: pid, newName: title)
            }
        }
    }

    // MARK: - iPad Responsive Split Workspace (>= 700pt) + Wide PA Briefing Rail (>= 1024pt)

    private func regularSplitShell(
        canShowInlineInspector: Bool,
        isWideBriefingLayout: Bool
    ) -> some View {
        let isInspectorOpen = canShowInlineInspector && store.isPadDiffInspectorVisible
        let showPersistentBriefingRail = isWideBriefingLayout
            && !store.hosts.isEmpty
            && !store.isShowingGlobalOverview
            && !isInspectorOpen
            && isBriefingRailVisible

        return HStack(spacing: 0) {
            if !store.isPadSidebarCollapsed {
                FleetDrawerView(store: store, isCompactOverlay: false)
                    .equatable()
                    .frame(width: OrbitSpacing.sidebarWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                OrbitHairline(axis: .vertical)
            }

            WorkspaceStagePane(
                store: store,
                showSidebarButton: true,
                isSidebarVisible: !store.isPadSidebarCollapsed,
                canShowInlineInspector: canShowInlineInspector,
                isWideBriefingLayout: isWideBriefingLayout,
                isBriefingRailVisible: showPersistentBriefingRail,
                onToggleSidebar: {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                        store.togglePadSidebarCollapsed()
                    }
                },
                onToggleBriefingRail: {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                        if store.isPadDiffInspectorVisible {
                            store.isPadDiffInspectorVisible = false
                            isBriefingRailVisible = true
                        } else {
                            isBriefingRailVisible.toggle()
                        }
                    }
                },
                onOpenWorkspaceScripts: presentWorkspaceScripts,
                onForkConversation: forkActiveConversation,
                onCompactContext: compactActiveAgentContext
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)

            if isInspectorOpen {
                OrbitHairline(axis: .vertical)
                AnyView(PadMultiTabInspectorView(store: store))
                    .frame(width: OrbitSpacing.inspectorWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else if showPersistentBriefingRail {
                OrbitHairline(axis: .vertical)
                AnyView(
                    PersonalAgentBriefingRailView(
                        store: store,
                        onClose: {
                            OrbitHaptics.trigger(.selection)
                            OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                                isBriefingRailVisible = false
                            }
                        }
                    )
                )
                .frame(width: OrbitSpacing.briefingRailWidth)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - iPhone Full-Screen Stage + Interactive Left-Edge Drawer (H-05)

    private func compactDrawerShell(availableWidth: CGFloat) -> some View {
        let drawerWidth = min(336, max(280, floor(availableWidth * 0.82)))
        return CompactDrawerTransition(
            isOpen: $store.isDrawerOpen,
            drawerWidth: drawerWidth,
            reduceMotion: reduceMotion,
            onOpen: { store.composerState.requestBlur() }
        ) {
            WorkspaceStagePane(
                store: store,
                showSidebarButton: true,
                isSidebarVisible: false,
                canShowInlineInspector: false,
                isWideBriefingLayout: false,
                isBriefingRailVisible: false,
                onToggleSidebar: {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
                        store.isDrawerOpen.toggle()
                    }
                },
                onToggleBriefingRail: {},
                onOpenWorkspaceScripts: presentWorkspaceScripts,
                onForkConversation: forkActiveConversation,
                onCompactContext: compactActiveAgentContext
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas.ignoresSafeArea())
        } drawer: {
            HStack(spacing: 0) {
                FleetDrawerView(store: store, isCompactOverlay: true)
                    .equatable()
                    .frame(width: drawerWidth)
                    .frame(maxHeight: .infinity)
                    .background(palette.drawer.ignoresSafeArea())

                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 0.5)
                    .ignoresSafeArea()
            }
        }
    }

    // MARK: - Modal Routing

    private func modalContent(for modal: ShellPresentedModal) -> AnyView {
        switch modal {
        case let .destination(destination, _):
            return sheetContent(for: destination)
        case let .workspaceScripts(hostId, workspaceId, title, _):
            return AnyView(
                WorkspaceScriptsSheet(
                    store: store,
                    hostId: hostId,
                    workspaceId: workspaceId,
                    workspaceTitle: title
                )
            )
        case let .subagentInspector(target, _):
            return AnyView(SubagentInspectorSheet(store: store, target: target))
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

    private func sheetContent(for destination: OrbitSheetDestination) -> AnyView {
        switch destination {
        case let .gitDiff(hostId, rootCwd):
            return AnyView(GitDiffSheet(store: store, targetHostId: hostId, targetRootCwd: rootCwd))
        case let .pty(hostId, rootCwd):
            return AnyView(NativePtySheet(store: store, targetHostId: hostId, targetRootCwd: rootCwd))
        case .qrPair:
            return AnyView(QrPairSheet(store: store))
        case .directoryBrowser:
            return AnyView(DirectoryBrowserSheet(store: store))
        case .settings:
            return AnyView(SettingsAndQuotasSheet(store: store, appearanceRaw: $appearanceRaw))
        case let .workspaceBoard(workspaceId, hostId):
            return AnyView(WorkspaceBoardSheet(store: store, workspaceId: workspaceId, hostId: hostId))
        case .sessionOverview:
            return AnyView(
                SessionOverviewSheet(store: store)
                    .modifier(renameAlert(isEnabled: true))
            )
        case .sideQuestion:
            return AnyView(SideQuestionSheet(store: store))
        case let .workspaceFiles(initialPath, hostId, rootCwd):
            return AnyView(WorkspaceFilesSheet(store: store, initialPath: initialPath, targetHostId: hostId, targetRootCwd: rootCwd))
        case .automations:
            return AnyView(AutomationsSheet(store: store))
        case .archivedThreads:
            return AnyView(ArchivedThreadsSheet(store: store))
        case let .spawnPeer(workspaceId, hostId):
            return AnyView(SpawnPeerSheet(store: store, workspaceId: workspaceId, hostId: hostId))
        case let .createWorkspace(hostId, projectRoot, projectName, isGitRepo, moveAgentId):
            return AnyView(
                CreateWorkspaceSheet(
                    store: store,
                    hostId: hostId,
                    projectRoot: projectRoot,
                    projectName: projectName,
                    isGitRepo: isGitRepo,
                    moveAgentId: moveAgentId
                )
            )
        case let .worktreeHandoff(workspaceId):
            return AnyView(WorktreeHandoffSheet(store: store, workspaceId: workspaceId))
        case .globalSearch:
            return AnyView(GlobalSearchSheet(store: store))
        case .personalRouter:
            return AnyView(PersonalRouterAndMeshSheet(store: store))
        case .personalAgentBriefing:
            return AnyView(
                PersonalAgentBriefingRailView(
                    store: store,
                    onClose: { store.activeSheet = nil }
                )
                .background(palette.canvas.ignoresSafeArea())
            )
        case .transcriptExport:
            return AnyView(TranscriptExportSheet(store: store))
        case .subagentsList:
            return AnyView(SubagentsListSheet(store: store))
        }
    }

    // MARK: - Subtle Toast & Error Banner (Top) + Archive Undo (Bottom Non-Blocking)

    private func bottomArchiveUndoOverlay(_ undo: OrbitPendingArchiveUndo) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: "archivebox")
                .font(OrbitTypography.iconSmall)
                .foregroundStyle(palette.fgSecondary)
            Text("Archived \"\(undo.title)\"")
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
            Button("Undo") {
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

    @ViewBuilder
    private var toastAndErrorOverlay: some View {
        let activeHost = store.activeHost
        let activeUpgrade = activeHost.flatMap { store.hostUpgradeStates[$0.hostId] }
        let hasConnectionBanner: Bool = {
            guard !store.hosts.isEmpty else { return false }
            if activeUpgrade?.isUpgrading == true { return true }
            if let err = activeUpgrade?.error, !err.isEmpty { return true }
            if let host = activeHost,
               !store.isVersionMismatchDismissed(for: host),
               store.isHostProtocolBehind(host) || store.isHostDaemonOutdated(host) {
                return true
            }
            return false
        }()
        let hasPeerStrip: Bool = {
            guard !store.hosts.isEmpty,
                  !store.isShowingGlobalOverview,
                  !store.isDraftNewSession,
                  let agent = store.activeAgent else {
                return false
            }
            if let pid = agent.parentAgentId, !pid.isEmpty {
                return false
            }
            if agent.clusterSuggestion != nil { return true }
            return OrbitSidebarLogic.shouldShowWorkspacePeerStrip(
                isExplicitCluster: store.activeWorkspace?.isCurated == true,
                peerCount: store.activeWorkspacePeers.count,
                groupTitle: store.activeWorkspace?.title
            )
        }()
        let topInset: CGFloat = 56
            + (hasConnectionBanner ? 44 : 0)
            + (hasPeerStrip ? 42 : 0)
            + (store.isStageFindBarVisible ? 48 : 0)
        if !store.isDrawerOpen {
            VStack(spacing: OrbitSpacing.sm) {
                if let message = store.toastMessage {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: store.toastIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(store.toastIsWarning ? palette.warning : palette.direct)
                        Text(message)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.sm)
                    .orbitGlassSurface(
                        in: Capsule(),
                        fallbackFill: palette.elevated,
                        fallbackBorder: palette.hairline,
                        fallbackShadowOpacity: 0.12
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let err = store.lastError {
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
                        .accessibilityLabel("Dismiss Error")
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
                    .padding(.horizontal, OrbitSpacing.lg)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, topInset)
        }
    }
}

// MARK: - Shared Workspace Header Context, Title Trigger & Menus (Mobile Header v2)

@MainActor
private struct WorkspaceHeaderContext {
    let store: OrbitIosStore
    let canShowInlineInspector: Bool

    var activeHost: FfiHostCard? {
        store.activeHost
    }

    var activeAgent: FfiAgentCard? {
        store.isDraftNewSession ? nil : store.activeAgent
    }

    var parentHostId: String? {
        guard let agent = activeAgent, let pid = agent.parentAgentId, !pid.isEmpty else { return nil }
        let trimmed = agent.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? store.selectedHostId : trimmed
    }

    var parentAgentId: String? {
        guard let agent = activeAgent, let pid = agent.parentAgentId, !pid.isEmpty else { return nil }
        return pid
    }

    var parentAgentTitle: String? {
        guard let pid = parentAgentId else { return nil }
        let phid = parentHostId ?? store.selectedHostId
        let title = store.detail(forHostId: phid)?.agents.first(where: { $0.agentId == pid })?.title
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? OrbitL10n.tr("Parent Session") : title
    }

    var isConnectionHealthy: Bool {
        guard let host = activeHost else { return false }
        switch host.connectionState {
        case .onlineDirect, .onlineRelay:
            return true
        case .connectingDirect, .connectingRelay, .disconnected:
            return false
        }
    }

    var isConnecting: Bool {
        guard let host = activeHost else { return false }
        switch host.connectionState {
        case .connectingDirect, .connectingRelay:
            return true
        case .onlineDirect, .onlineRelay, .disconnected:
            return false
        }
    }

    var isWorktree: Bool {
        if let branch = activeAgent?.worktreeBranch, !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return store.activeWorkspace?.isWorktree == true
    }

    var resolvedGitBranch: String {
        if let wb = activeAgent?.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !wb.isEmpty {
            return wb
        }
        if let wsBranch = store.activeWorkspace?.gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !wsBranch.isEmpty {
            return wsBranch
        }
        return store.activeGitBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var model: OrbitHeaderDisplayModel {
        let hostName = activeHost?.displayName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedHostName = hostName.isEmpty ? (activeHost?.hostId ?? "") : hostName
        return OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: !store.hosts.isEmpty,
            isShowingGlobalOverview: store.isShowingGlobalOverview,
            isShowingPaSetup: false,
            isPersonalAgentSession: activeAgent?.isPersonalRouter == true,
            isDraft: !store.hosts.isEmpty && !store.isShowingGlobalOverview && activeAgent == nil,
            isNetworkOffline: store.isNetworkOffline,
            agentTitle: activeAgent?.title ?? "",
            parentAgentTitle: parentAgentTitle,
            activeCwd: store.activeCwd,
            hostName: resolvedHostName,
            hostCount: store.hosts.count,
            isConnectionHealthy: isConnectionHealthy,
            isConnecting: isConnecting,
            gitBranch: resolvedGitBranch,
            isWorktree: isWorktree
        ))
    }

    var primaryTitle: String {
        switch model.titleKind {
        case .orbit:
            return "Orbit"
        case .overview:
            return OrbitL10n.tr("Overview")
        case .personalAgent:
            return OrbitL10n.tr("Personal Agent")
        case .newConversation:
            return OrbitL10n.tr("New Conversation")
        case .text:
            return model.titleText
        }
    }

    var renderedSubtitleText: String {
        switch model.subtitleKind {
        case .none:
            return ""
        case .hostsCount:
            return "\(store.hosts.count) \(OrbitL10n.tr("hosts"))"
        case .networkOffline:
            return OrbitL10n.tr("No Internet")
        case .connecting:
            return OrbitL10n.tr("Reconnecting…")
        case .offline:
            return OrbitL10n.tr("Offline · Tap to reconnect")
        case .subagentParent:
            let parent = model.subtitlePrimary.isEmpty ? OrbitL10n.tr("Parent Session") : model.subtitlePrimary
            return "\(OrbitL10n.tr("Subagent")) · \(parent)"
        case .worktreeBranch:
            return model.subtitlePrimary
        case .hostWorktree:
            return "\(model.subtitlePrimary) · \(model.subtitleSecondary)"
        case .hostRepo:
            return "\(model.subtitlePrimary) / \(model.subtitleSecondary)"
        case .repoBranch:
            return "\(model.subtitlePrimary) · \(model.subtitleSecondary)"
        case .repo:
            return model.subtitlePrimary
        case .hostSelectProject:
            return "\(model.subtitlePrimary) · \(OrbitL10n.tr("Select folder"))"
        case .selectProject:
            return OrbitL10n.tr("Select folder")
        }
    }

    var transportHeaderSummary: String? {
        guard let host = activeHost else { return nil }
        let name = host.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.isEmpty ? host.hostId : name
        let route = OrbitFormatters.compactTopBarConnectionLabel(for: host)
        if let ping = host.lastPingMs, isConnectionHealthy {
            return "\(label) · \(route) (\(ping)ms)"
        }
        return "\(label) · \(route)"
    }

    var terminalCount: Int {
        store.currentHostDetail?.terminals.count ?? 0
    }

    var diffMenuSubtitle: String? {
        let totals = store.diffTotals
        guard totals.fileCount > 0 else { return nil }
        let unit = totals.fileCount == 1 ? "file" : "files"
        if totals.additions > 0 || totals.deletions > 0 {
            return "\(totals.fileCount) \(unit) · +\(totals.additions) -\(totals.deletions)"
        }
        return "\(totals.fileCount) \(unit)"
    }

    var subagentCount: Int {
        let managed = store.activeManagedSubagents
            .filter { !store.isSubagentArchived(kind: "managed", id: $0.agentId) }
            .count
        let provider = store.activeProviderSubagents
            .filter { !store.isSubagentArchived(kind: "native", id: $0.subagentId) }
            .count
        return managed + provider
    }

    var isPinned: Bool {
        guard let hid = store.selectedHostId, let aid = activeAgent?.agentId else { return false }
        return store.isThreadPinned(hostId: hid, agentId: aid)
    }

    func overviewDotColor(palette: OrbitPalette) -> Color? {
        guard let agent = activeAgent, let hid = store.selectedHostId else { return nil }
        if agent.isPersonalRouter {
            return store.totalPendingApprovals > 0 ? palette.warning : nil
        }
        switch store.overviewBadgeTone(forAgent: agent, hostId: hid) {
        case .critical: return palette.warning
        case .accent: return palette.direct
        case .muted: return palette.accentSky
        case .none: return nil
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
private func workspaceHeaderEnvironmentMenuItems(
    store: OrbitIosStore,
    canShowInlineInspector: Bool,
    ctx: WorkspaceHeaderContext,
    onOpenWorkspaceScripts: @escaping (String, String, String) -> Void
) -> some View {
    Section(ctx.transportHeaderSummary ?? "") {
        Button {
            store.hapticLight()
            store.openDirectoryBrowser()
        } label: {
            Label(OrbitL10n.tr("Open Folder"), systemImage: "folder")
        }

        if !ctx.model.isCwdUnset {
            Button {
                store.copyPathToClipboard(store.activeCwd)
            } label: {
                Label(OrbitL10n.tr("Copy Path"), systemImage: "square.on.square")
            }
        }
    }

    Section(OrbitL10n.tr("Workspace Tools")) {
        Button {
            OrbitHaptics.trigger(.selection)
            store.openWorkspaceFiles()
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
            store.openTerminal()
        } label: {
            Text(OrbitL10n.tr("Terminal"))
            if ctx.terminalCount > 0 {
                Text("\(ctx.terminalCount) active")
            }
            Image(systemName: "terminal")
        }

        if let ws = store.activeWorkspace {
            Button {
                OrbitHaptics.trigger(.selection)
                store.openWorkspaceBoard(workspaceId: ws.workspaceId)
            } label: {
                Text(OrbitL10n.tr("Mission Board"))
                if ws.boardRevision > 0 {
                    Text("v\(ws.boardRevision)")
                }
                Image(systemName: "doc.richtext")
            }

            if let hid = store.selectedHostId {
                Button {
                    onOpenWorkspaceScripts(hid, ws.workspaceId, ws.title)
                } label: {
                    let runningScripts = store.workspaceScripts(hostId: hid, workspaceId: ws.workspaceId)
                        .filter { $0.status == .running }
                        .count
                    Text(OrbitL10n.tr("Dev Scripts"))
                    if runningScripts > 0 {
                        Text("\(runningScripts) running")
                    }
                    Image(systemName: "play.rectangle")
                }
            }

            Button {
                OrbitHaptics.trigger(.selection)
                store.presentSheetSafely(.worktreeHandoff(workspaceId: ws.workspaceId))
            } label: {
                Label(OrbitL10n.tr("Worktree Handoff"), systemImage: "arrow.triangle.branch")
            }
        }

        if let aid = ctx.activeAgent?.agentId,
           store.activeWorkspace == nil,
           !store.activeProjectCuratedWorkspaces.isEmpty {
            Menu {
                ForEach(store.activeProjectCuratedWorkspaces, id: \.workspaceId) { ws in
                    Button {
                        store.moveAgentToWorkspace(agentId: aid, targetWorkspaceId: ws.workspaceId)
                    } label: {
                        Label(ws.title, systemImage: "square.stack.3d.up")
                    }
                }
                Divider()
                Button {
                    let proj = store.activeProjectGroup
                    store.presentSheetSafely(.createWorkspace(
                        hostId: store.selectedHostId,
                        projectRoot: store.activeProjectRoot,
                        projectName: proj?.name ?? OrbitFormatters.shortPath(store.activeProjectRoot),
                        isGitRepo: proj?.isGitRepo ?? store.isActiveCwdGitRepo,
                        moveAgentId: aid
                    ))
                } label: {
                    Label(OrbitL10n.tr("New Mission Workspace…"), systemImage: "plus.rectangle.on.folder")
                }
            } label: {
                Label(OrbitL10n.tr("Group into Workspace…"), systemImage: "tray.and.arrow.up")
            }
        }
    }
}

private struct WorkspaceHeaderTitleTrigger: View {
    @ObservedObject var store: OrbitIosStore
    let canShowInlineInspector: Bool
    let onOpenWorkspaceScripts: (String, String, String) -> Void

    @Environment(\.orbitPalette) private var palette

    private var ctx: WorkspaceHeaderContext {
        WorkspaceHeaderContext(store: store, canShowInlineInspector: canShowInlineInspector)
    }

    var body: some View {
        let model = ctx.model
        if model.mode == .draft {
            EmptyView()
        } else if model.titleAction == .pairHost {
            Button {
                store.activeSheet = .qrPair
            } label: {
                Text(ctx.primaryTitle)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Pair Host")
        } else if model.titleAction == .reconnect, let host = ctx.activeHost {
            Button {
                OrbitHaptics.trigger(.selection)
                store.reconnectHost(host.hostId)
            } label: {
                titleStack(model: model)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(ctx.primaryTitle), \(ctx.renderedSubtitleText)")
        } else if model.titleAction == .workspaceMenu {
            Menu {
                workspaceHeaderEnvironmentMenuItems(
                    store: store,
                    canShowInlineInspector: canShowInlineInspector,
                    ctx: ctx,
                    onOpenWorkspaceScripts: onOpenWorkspaceScripts
                )
            } label: {
                titleStack(model: model)
            }
            .buttonStyle(.plain)
            .tint(palette.fgPrimary)
            .accessibilityLabel("\(ctx.primaryTitle), \(ctx.renderedSubtitleText)")
        } else {
            titleStack(model: model)
        }
    }

    @ViewBuilder
    private func titleStack(model: OrbitHeaderDisplayModel) -> some View {
        let subtitle = ctx.renderedSubtitleText
        VStack(alignment: .leading, spacing: 1) {
            Text(ctx.primaryTitle)
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            if !subtitle.isEmpty {
                HStack(spacing: 4) {
                    switch model.degradedTone {
                    case .none:
                        if model.subtitleKind == .worktreeBranch || model.subtitleKind == .hostWorktree {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                    case .connecting:
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 10)
                    case .warning:
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 6, height: 6)
                    case .danger:
                        Circle()
                            .fill(palette.danger)
                            .frame(width: 6, height: 6)
                    }

                    Text(subtitle)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(subtitleColor(for: model.degradedTone))
                        .lineLimit(1)

                    if model.showsTitleChevron {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted.opacity(0.75))
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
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

@MainActor
@ViewBuilder
private func workspaceHeaderMoreMenuItems(
    store: OrbitIosStore,
    canShowInlineInspector: Bool,
    ctx: WorkspaceHeaderContext,
    isWideBriefingLayout: Bool = false,
    isBriefingRailVisible: Bool = false,
    onToggleBriefingRail: @escaping () -> Void = {},
    onOpenWorkspaceScripts: @escaping (String, String, String) -> Void,
    onForkConversation: @escaping (Bool) -> Void,
    onCompactContext: @escaping (String) -> Void
) -> some View {
    if isWideBriefingLayout && ctx.model.mode != .personalAgent && ctx.model.mode != .overview {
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

    if let agent = ctx.activeAgent, ctx.model.mode != .overview {
        // Pure Conversation Actions (1:1 aligned with Desktop TopBar `•••` menu)
        Section {
            Button {
                OrbitHaptics.trigger(.selection)
                store.isStageFindBarVisible = true
            } label: {
                Label(OrbitL10n.tr("Find in Chat"), systemImage: "magnifyingglass")
            }

            if !agent.isPersonalRouter {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.presentSheetSafely(.subagentsList)
                } label: {
                    Text(OrbitL10n.tr("Subagents"))
                    if ctx.subagentCount > 0 {
                        Text("\(ctx.subagentCount)")
                    } else if store.activeRunningBackgroundTaskCount > 0 {
                        Text("\(store.activeRunningBackgroundTaskCount) running")
                    }
                    Image(systemName: "person.2")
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
                    onCompactContext(agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Compact Context"), systemImage: "rectangle.compress.vertical")
                }
            }
        }

        Section {
            if !agent.isPersonalRouter {
                Button {
                    onForkConversation(false)
                } label: {
                    Label(OrbitL10n.tr("Fork"), systemImage: "tuningfork")
                }

                if store.isActiveCwdGitRepo {
                    Button {
                        onForkConversation(true)
                    } label: {
                        Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "arrow.triangle.branch")
                    }
                }
            }

            if let hid = store.selectedHostId {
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

        Section {
            if let hid = store.selectedHostId {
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

        Section {
            if ctx.parentAgentId != nil {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.detachAgent(agent.agentId)
                } label: {
                    Label(OrbitL10n.tr("Detach Subagent"), systemImage: "arrow.up.right.square")
                }
            }

            Button(role: .destructive) {
                OrbitHaptics.trigger(.warning)
                if let pid = ctx.parentAgentId, !pid.isEmpty {
                    let phid = ctx.parentHostId
                    store.archiveManagedSubagent(agent.agentId)
                    ctx.navigateBackToParent(hostId: phid, agentId: pid)
                } else {
                    store.archiveSession(agent.agentId)
                }
            } label: {
                Label {
                    Text(OrbitL10n.tr("Archive"))
                } icon: {
                    Image(systemName: "archivebox")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color(uiColor: .systemRed), Color(uiColor: .systemRed))
                }
            }
            .tint(nil)
        }
    } else {
        // Draft / Overview state: keep workspace tools directly reachable from `•••`
        workspaceHeaderEnvironmentMenuItems(
            store: store,
            canShowInlineInspector: canShowInlineInspector,
            ctx: ctx,
            onOpenWorkspaceScripts: onOpenWorkspaceScripts
        )
    }
}

@MainActor
private struct ArchiveUndoPlacement<Banner: View>: View {
    @ObservedObject private var dockMetrics = OrbitStageDockMetrics.shared
    let viewportHeight: CGFloat
    let banner: Banner

    init(viewportHeight: CGFloat, @ViewBuilder banner: () -> Banner) {
        self.viewportHeight = viewportHeight
        self.banner = banner()
    }

    var body: some View {
        let clearance = max(76, dockMetrics.bottomDockHeight + 12)
        let placeAtTop = viewportHeight < clearance + 120
        banner
            .padding(placeAtTop ? .top : .bottom, placeAtTop ? OrbitSpacing.sm : clearance)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placeAtTop ? .top : .bottom)
    }
}

// The two panes are built by the shell. Interactive translation only invalidates this wrapper.
@MainActor
private struct CompactDrawerTransition<Stage: View, Drawer: View>: View {
    @Binding var isOpen: Bool
    let drawerWidth: CGFloat
    let reduceMotion: Bool
    let onOpen: () -> Void
    let stage: Stage
    let drawer: () -> Drawer

    @Environment(\.orbitPalette) private var palette
    @GestureState private var drawerDragTranslation: CGFloat
    @State private var edgeOpeningTranslation: CGFloat = 0
    @State private var isDrawerMounted = false
    @State private var isDrawerScrimBlocking = false
    @State private var scrimReleaseTask: Task<Void, Never>?
    @State private var scrimReleaseGeneration: UInt64 = 0

    init(
        isOpen: Binding<Bool>,
        drawerWidth: CGFloat,
        reduceMotion: Bool,
        onOpen: @escaping () -> Void,
        @ViewBuilder stage: () -> Stage,
        @ViewBuilder drawer: @escaping () -> Drawer
    ) {
        _isOpen = isOpen
        self.drawerWidth = drawerWidth
        self.reduceMotion = reduceMotion
        self.onOpen = onOpen
        self.stage = stage()
        self.drawer = drawer
        _drawerDragTranslation = GestureState(
            wrappedValue: 0,
            resetTransaction: Transaction(animation: OrbitMotion.resolve(OrbitMotion.drawerSpring, reduceMotion: reduceMotion))
        )
    }

    private var progress: CGFloat {
        let distance = isOpen ? drawerWidth + drawerDragTranslation : edgeOpeningTranslation
        return min(1, max(0, distance / drawerWidth))
    }

    var body: some View {
        let currentProgress = progress
        let generation = scrimReleaseGeneration
        return ZStack(alignment: .leading) {
            stage
                .overlay {
                    Rectangle()
                        .fill(Color.black)
                        .opacity((palette.isDark ? 0.44 : 0.22) * Double(currentProgress))
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                .overlay {
                    if isOpen || isDrawerScrimBlocking || currentProgress > 0.01 {
                        Rectangle()
                            .fill(Color.clear)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if isOpen { closeDrawer() }
                            }
                            .gesture(closeGesture)
                            .accessibilityHidden(true)
                    }
                }
                .offset(x: drawerWidth * currentProgress)

            if isDrawerMounted || isOpen || currentProgress > 0 || isDrawerScrimBlocking {
                drawer()
                    .offset(x: drawerWidth * (currentProgress - 1))
                    .opacity(currentProgress > 0 || isDrawerScrimBlocking ? 1 : 0)
                    .allowsHitTesting(isOpen)
                    .accessibilityHidden(!isOpen)
            }
        }
        .modifier(CompactDrawerProgressObserver(progress: currentProgress) {
            releaseScrim(generation: generation)
        })
        .animation(OrbitMotion.resolve(OrbitMotion.drawerSpring, reduceMotion: reduceMotion), value: isOpen)
        .background {
            DrawerEdgePanBridge(
                isEnabled: !isOpen && !isDrawerScrimBlocking,
                onChanged: { translation in
                    if translation > 0 { isDrawerMounted = true }
                    edgeOpeningTranslation = translation
                },
                onEnded: finishEdgeOpening
            )
            .allowsHitTesting(false)
        }
        .onAppear {
            isDrawerMounted = isDrawerMounted || isOpen
            isDrawerScrimBlocking = isOpen
        }
        .onChange(of: isOpen) { open in
            if open {
                isDrawerMounted = true
                cancelScrimRelease()
                isDrawerScrimBlocking = true
                onOpen()
            } else if reduceMotion {
                cancelScrimRelease()
                isDrawerScrimBlocking = false
            } else {
                armScrimRelease()
            }
        }
        .onChange(of: reduceMotion) { reduced in
            if reduced && !isOpen {
                cancelScrimRelease()
                isDrawerScrimBlocking = false
            }
        }
        .onDisappear { cancelScrimRelease() }
    }

    private func finishEdgeOpening(translation: CGFloat, velocity: CGFloat, cancelled: Bool) {
        let shouldOpen = !cancelled && (translation > 72 || translation + velocity * 0.18 > 140)
        if !shouldOpen && edgeOpeningTranslation > 0 && !reduceMotion {
            isDrawerScrimBlocking = true
            armScrimRelease()
        }
        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
            edgeOpeningTranslation = 0
            if shouldOpen { isOpen = true }
        }
        if shouldOpen { OrbitHaptics.trigger(.selection) }
    }

    private func closeDrawer() {
        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
            isOpen = false
        }
    }

    private var closeGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .updating($drawerDragTranslation) { value, state, _ in
                guard isOpen else { return }
                let dx = value.translation.width
                if dx < 0 && abs(dx) > abs(value.translation.height) * 1.6 {
                    state = dx
                }
            }
            .onEnded { value in
                guard isOpen else { return }
                let dx = value.translation.width
                guard dx < 0 && abs(dx) > abs(value.translation.height) * 1.6 else { return }
                if dx < -64 || value.predictedEndTranslation.width < -130 {
                    closeDrawer()
                }
            }
    }

    private func armScrimRelease() {
        // The progress observer releases on completion. A no-op or interrupted animation can
        // skip interpolation, so retain a fallback beyond the spring's settling time.
        scrimReleaseTask?.cancel()
        let generation = scrimReleaseGeneration
        scrimReleaseTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 650_000_000)
            } catch {
                return
            }
            releaseScrim(generation: generation)
        }
    }

    private func releaseScrim(generation: UInt64) {
        guard !isOpen, edgeOpeningTranslation == 0, generation == scrimReleaseGeneration else { return }
        cancelScrimRelease()
        isDrawerScrimBlocking = false
    }

    private func cancelScrimRelease() {
        scrimReleaseTask?.cancel()
        scrimReleaseTask = nil
        scrimReleaseGeneration &+= 1
    }
}

private struct CompactDrawerProgressObserver: AnimatableModifier {
    var progress: CGFloat
    let onClosed: () -> Void

    var animatableData: CGFloat {
        get { progress }
        set {
            progress = newValue
            if newValue == 0 {
                DispatchQueue.main.async { [onClosed] in onClosed() }
            }
        }
    }

    func body(content: Content) -> some View { content }
}

// Install the recognizer on the window via a non-interactive probe. No clear view covers Stage.
private struct DrawerEdgePanBridge: UIViewRepresentable {
    let isEnabled: Bool
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat, Bool) -> Void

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
        weak var probe: WindowProbe?
        var onChanged: ((CGFloat) -> Void)?
        var onEnded: ((CGFloat, CGFloat, Bool) -> Void)?
        lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            return pan
        }()

        func attach(to window: UIWindow?) {
            guard pan.view !== window else { return }
            pan.view?.removeGestureRecognizer(pan)
            window?.addGestureRecognizer(pan)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let probe, let window = probe.window else { return false }
            let point = touch.location(in: probe)
            let windowPoint = touch.location(in: window)
            return windowPoint.x < 24 && probe.bounds.contains(point)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let velocity = pan.velocity(in: pan.view)
            return velocity.x > abs(velocity.y) * 1.6
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            let translation = max(0, pan.translation(in: pan.view).x)
            switch pan.state {
            case .began, .changed:
                onChanged?(translation)
            case .ended:
                onEnded?(translation, pan.velocity(in: pan.view).x, false)
            case .cancelled, .failed:
                onEnded?(translation, 0, true)
            default:
                break
            }
        }
    }
}

// MARK: - Workspace Stage Pane (iOS 26+ Native Liquid Glass NavigationStack + Pre-26 Scroll-Reactive Header)

private struct WorkspaceStagePane: View {
    @ObservedObject var store: OrbitIosStore
    let showSidebarButton: Bool
    var isSidebarVisible: Bool = false
    let canShowInlineInspector: Bool
    var isWideBriefingLayout: Bool = false
    var isBriefingRailVisible: Bool = false
    let onToggleSidebar: () -> Void
    var onToggleBriefingRail: () -> Void = {}
    var onOpenWorkspaceScripts: (String, String, String) -> Void = { _, _, _ in }
    var onForkConversation: (Bool) -> Void = { _ in }
    var onCompactContext: (String) -> Void = { _ in }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isStageScrolledFromTop: Bool = false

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
        if #available(iOS 26.0, *) {
            NavigationStack {
                AnyView(StreamStageView(store: store, onScrolledFromTopChanged: nil))
                .navigationTitle(ctx.model.mode == .draft ? "" : ctx.primaryTitle)
                .navigationBarTitleDisplayMode(.inline)
                .animation(nil, value: store.selectedAgentId)
                .toolbar {
                    if ctx.model.showsLeadingBack {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                ctx.navigateBackToParent()
                            } label: {
                                Image(systemName: "chevron.left")
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .accessibilityLabel(OrbitL10n.tr("Back to Parent Session"))
                        }
                    } else if showSidebarButton {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(action: onToggleSidebar) {
                                Image(systemName: "sidebar.left")
                                    .foregroundStyle(palette.fgPrimary)
                                    .overlay(alignment: .topTrailing) {
                                        if !isSidebarVisible && store.totalPendingApprovals > 0 {
                                            Circle()
                                                .fill(palette.warning)
                                                .frame(width: 6.5, height: 6.5)
                                                .offset(x: 2, y: -2)
                                        }
                                    }
                            }
                            .accessibilityLabel("Toggle Fleet Sidebar")
                        }
                    }

                    if ctx.model.mode != .draft {
                        ToolbarItem(placement: .title) {
                            WorkspaceHeaderTitleTrigger(
                                store: store,
                                canShowInlineInspector: canShowInlineInspector,
                                onOpenWorkspaceScripts: onOpenWorkspaceScripts
                            )
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }

                    trailingToolbarContent(ctx: ctx)
                }
            }
        } else {
            VStack(spacing: 0) {
                WorkspaceTopBar(
                    store: store,
                    showSidebarButton: showSidebarButton,
                    isSidebarVisible: isSidebarVisible,
                    canShowInlineInspector: canShowInlineInspector,
                    isWideBriefingLayout: isWideBriefingLayout,
                    isBriefingRailVisible: isBriefingRailVisible,
                    onToggleSidebar: onToggleSidebar,
                    onToggleBriefingRail: onToggleBriefingRail,
                    onTriggerOverviewOrBriefing: { triggerOverviewOrBriefing(ctx: ctx) },
                    onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                    onForkConversation: onForkConversation,
                    onCompactContext: onCompactContext
                )
                .animation(nil, value: store.selectedAgentId)
                OrbitHairline()
                    .opacity(ctx.model.allowsScrollDivider && isStageScrolledFromTop ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isStageScrolledFromTop)
                AnyView(StreamStageView(store: store, onScrolledFromTopChanged: { scrolled in
                    if isStageScrolledFromTop != scrolled {
                        isStageScrolledFromTop = scrolled
                    }
                }))
            }
        }
    }

    @available(iOS 26.0, *)
    @ToolbarContentBuilder
    private func trailingToolbarContent(ctx: WorkspaceHeaderContext) -> some ToolbarContent {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            if store.hosts.isEmpty {
                if !isSidebarVisible {
                    ToolbarItem(placement: .topBarPinnedTrailing) {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.presentSheetSafely(.settings)
                        } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                    }
                }
            } else {
                if ctx.model.showsOverviewButton {
                    let dotColor = ctx.overviewDotColor(palette: palette)
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            triggerOverviewOrBriefing(ctx: ctx)
                        } label: {
                            Image(systemName: "list.bullet.rectangle")
                                .foregroundStyle(
                                    (ctx.model.mode == .personalAgent && isWideBriefingLayout && isBriefingRailVisible)
                                        ? palette.primary
                                        : palette.fgPrimary
                                )
                                .overlay(alignment: .topTrailing) {
                                    if let dotColor {
                                        Circle()
                                            .fill(dotColor)
                                            .frame(width: 6.5, height: 6.5)
                                            .offset(x: 2, y: -2)
                                    }
                                }
                        }
                        .accessibilityLabel(
                            ctx.model.mode == .personalAgent
                                ? OrbitL10n.tr("Personal Agent Briefing")
                                : OrbitL10n.tr("Session Overview")
                        )
                    }
                }

                ToolbarOverflowMenu {
                    workspaceHeaderMoreMenuItems(
                        store: store,
                        canShowInlineInspector: canShowInlineInspector,
                        ctx: ctx,
                        isWideBriefingLayout: isWideBriefingLayout,
                        isBriefingRailVisible: isBriefingRailVisible,
                        onToggleBriefingRail: onToggleBriefingRail,
                        onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                        onForkConversation: onForkConversation,
                        onCompactContext: onCompactContext
                    )
                }
            }
        } else {
            trailingToolbarContentIOS26(ctx: ctx)
        }
        #else
        trailingToolbarContentIOS26(ctx: ctx)
        #endif
    }

    @available(iOS 26.0, *)
    @ToolbarContentBuilder
    private func trailingToolbarContentIOS26(ctx: WorkspaceHeaderContext) -> some ToolbarContent {
        if store.hosts.isEmpty {
            if !isSidebarVisible {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.presentSheetSafely(.settings)
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
            }
        } else {
            // Strict <= 2 trailing monochrome controls: [Overview / Briefing] + [•••]
            ToolbarItemGroup(placement: .topBarTrailing) {
                if ctx.model.showsOverviewButton {
                    let dotColor = ctx.overviewDotColor(palette: palette)
                    Button {
                        triggerOverviewOrBriefing(ctx: ctx)
                    } label: {
                        Image(systemName: "list.bullet.rectangle")
                            .foregroundStyle(
                                (ctx.model.mode == .personalAgent && isWideBriefingLayout && isBriefingRailVisible)
                                    ? palette.primary
                                    : palette.fgPrimary
                            )
                            .overlay(alignment: .topTrailing) {
                                if let dotColor {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 6.5, height: 6.5)
                                        .offset(x: 2, y: -2)
                                }
                            }
                    }
                    .accessibilityLabel(
                        ctx.model.mode == .personalAgent
                            ? OrbitL10n.tr("Personal Agent Briefing")
                            : OrbitL10n.tr("Session Overview")
                    )
                }

                Menu {
                    workspaceHeaderMoreMenuItems(
                        store: store,
                        canShowInlineInspector: canShowInlineInspector,
                        ctx: ctx,
                        isWideBriefingLayout: isWideBriefingLayout,
                        isBriefingRailVisible: isBriefingRailVisible,
                        onToggleBriefingRail: onToggleBriefingRail,
                        onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                        onForkConversation: onForkConversation,
                        onCompactContext: onCompactContext
                    )
                } label: {
                    Label("More Actions", systemImage: "ellipsis")
                }
            }
        }
    }
}

// MARK: - Workspace Top Bar (Pre-iOS 26 Fallback, 48pt Height, Monochrome Borderless)

struct WorkspaceTopBar: View {
    @ObservedObject var store: OrbitIosStore
    let showSidebarButton: Bool
    var isSidebarVisible: Bool = false
    let canShowInlineInspector: Bool
    var isWideBriefingLayout: Bool = false
    var isBriefingRailVisible: Bool = false
    let onToggleSidebar: () -> Void
    var onToggleBriefingRail: () -> Void = {}
    var onTriggerOverviewOrBriefing: () -> Void = {}
    var onOpenWorkspaceScripts: (String, String, String) -> Void = { _, _, _ in }
    var onForkConversation: (Bool) -> Void = { _ in }
    var onCompactContext: (String) -> Void = { _ in }

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let ctx = WorkspaceHeaderContext(
            store: store,
            canShowInlineInspector: canShowInlineInspector
        )
        HStack(spacing: OrbitSpacing.xs) {
            if ctx.model.showsLeadingBack {
                Button {
                    ctx.navigateBackToParent()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(OrbitTypography.icon)
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Back to Parent Session"))
                .padding(.leading, -OrbitSpacing.sm)
            } else if showSidebarButton {
                Button(action: onToggleSidebar) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "sidebar.left")
                            .font(OrbitTypography.icon)
                            .foregroundStyle(palette.fgPrimary)
                            .padding(OrbitSpacing.xs)

                        if !isSidebarVisible && store.totalPendingApprovals > 0 {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 6, height: 6)
                                .offset(x: 1, y: 1)
                        }
                    }
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Toggle Fleet Sidebar")
                .padding(.leading, -OrbitSpacing.sm)
            }

            if ctx.model.mode != .draft {
                WorkspaceHeaderTitleTrigger(
                    store: store,
                    canShowInlineInspector: canShowInlineInspector,
                    onOpenWorkspaceScripts: onOpenWorkspaceScripts
                )
                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            }

            Spacer(minLength: OrbitSpacing.xs)

            if store.hosts.isEmpty {
                if !isSidebarVisible {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.presentSheetSafely(.settings)
                    } label: {
                        Image(systemName: "gearshape")
                            .font(OrbitTypography.icon)
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settings")
                    .padding(.trailing, -OrbitSpacing.sm)
                }
            } else {
                if ctx.model.showsOverviewButton {
                    let dotColor = ctx.overviewDotColor(palette: palette)
                    Button(action: onTriggerOverviewOrBriefing) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "list.bullet.rectangle")
                                .font(OrbitTypography.icon)
                                .foregroundStyle(
                                    (ctx.model.mode == .personalAgent && isWideBriefingLayout && isBriefingRailVisible)
                                        ? palette.primary
                                        : palette.fgPrimary
                                )
                                .padding(OrbitSpacing.xs)
                            if let dotColor {
                                Circle()
                                    .fill(dotColor)
                                    .frame(width: 6, height: 6)
                                    .offset(x: 1, y: 1)
                            }
                        }
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        ctx.model.mode == .personalAgent
                            ? OrbitL10n.tr("Personal Agent Briefing")
                            : OrbitL10n.tr("Session Overview")
                    )
                }

                Menu {
                    workspaceHeaderMoreMenuItems(
                        store: store,
                        canShowInlineInspector: canShowInlineInspector,
                        ctx: ctx,
                        isWideBriefingLayout: isWideBriefingLayout,
                        isBriefingRailVisible: isBriefingRailVisible,
                        onToggleBriefingRail: onToggleBriefingRail,
                        onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                        onForkConversation: onForkConversation,
                        onCompactContext: onCompactContext
                    )
                } label: {
                    Image(systemName: "ellipsis")
                        .font(OrbitTypography.icon)
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .tint(palette.fgPrimary)
                .accessibilityLabel("More Actions")
                .padding(.trailing, -OrbitSpacing.sm)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .frame(minHeight: 48)
        .background(palette.canvas)
    }
}

// MARK: - iPad 3rd-Column Multi-Tab Inspector (Overview / Diff / Board / Files / Side Q&A)

private struct PadMultiTabInspectorView: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    private var availableTabs: [OrbitPadInspectorTab] {
        var tabs: [OrbitPadInspectorTab] = [.overview, .diff]
        if let ws = store.activeWorkspace, ws.isCurated || store.activeWorkspacePeers.count > 1 {
            tabs.append(.board)
        }
        tabs.append(.files)
        tabs.append(.sideQuestion)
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
                                        Text(OrbitL10n.tr(tab.label))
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
                    .onChange(of: store.padInspectorTab) { nextTab in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(nextTab, anchor: .center)
                        }
                    }
                }

                Button {
                    store.hapticLight()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                        store.isPadDiffInspectorVisible = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Inspector")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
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
            }
        }
        .background(palette.drawer)
        .onChange(of: availableTabs.count) { _ in
            if !availableTabs.contains(store.padInspectorTab) {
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
                TextField("Title", text: $primaryField)
                if case .agent = editingTarget {
                    TextField("Peer @handle (optional)", text: $secondaryField)
                }
                Button("Save") {
                    if let target = editingTarget {
                        onCommit(target, primaryField, secondaryField)
                    }
                    clearRequest()
                }
                Button("Cancel", role: .cancel, action: clearRequest)
            } message: {
                if case .agent = editingTarget {
                    Text("Title appears in the sidebar; optional @handle labels peer tabs.")
                } else {
                    Text("Enter a new display name.")
                }
            }
    }

    private func prepareFields(for target: OrbitRenameTarget?) {
        switch target {
        case let .agent(_, _, title, handle):
            primaryField = title
            secondaryField = handle ?? ""
        case let .workspace(_, _, title), let .project(_, title):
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
                    .frame(width: 32, height: 32)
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
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Hide Briefing"))
        }
        .padding(.horizontal, OrbitSpacing.md)
        .frame(height: 44)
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
                    OrbitSubagentAvatarView(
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
                            secondaryMeta: hostItems.count > 1 ? decision.hostName : nil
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
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(host.online ? palette.direct : palette.fgMuted)
                                        .frame(width: 6, height: 6)
                                    Text(host.name)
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
                OrbitSubagentAvatarView(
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
                        secondaryMeta: hostItems.count > 1 ? worker.hostName : nil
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
