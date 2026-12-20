import Combine
import SwiftUI

// MARK: - Coarse Root Stage Observer (Zero 30Hz Prose Invalidation on Root Container)

@MainActor
private final class StreamStageCoarseObserver: ObservableObject {
    /// Emits strictly when the active transcript transitions between empty and non-empty so
    /// 30Hz prose token deltas never trigger `StreamStageView.body`, `OmniComposerView`,
    /// `StickyDecisionDock`, `SessionPlanShelfView`, or `WorkspacePeerStripView`.
    let hasTurnsPublisher: AnyPublisher<Bool, Never>

    init(stageState: OrbitStageStreamState) {
        self.hasTurnsPublisher = stageState.$agentStage
            .map { !($0?.turns.isEmpty ?? true) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

// MARK: - Stream Stage View (Row-Flattened, 1-Screen Auto-Prefetch, Feather Veil, H-09..H-21, H-61)

struct StreamStageView: View {
    @ObservedObject var store: OrbitIosStore
    private let stageState: OrbitStageStreamState
    @StateObject private var coarseObserver: StreamStageCoarseObserver
    @StateObject private var expansionStore = StageRowExpansionStore()
    @StateObject private var scrollController = StageScrollAnchorController()
    @StateObject private var turnActions: StageTurnActions

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitStageDockMetrics) private var dockMetrics
    @State private var hasTurns: Bool
    @State private var isBottomAnchorMounted: Bool = true
    @State private var wasPinnedToBottom: Bool = true
    @State private var isAutoPrefetchInFlight: Bool = false
    @State private var autoPrefetchTask: Task<Void, Never>? = nil
    @State private var autoPrefetchGeneration: UInt64 = 0
    @State private var topChromeHeight: CGFloat = 0
    @State private var bottomDockHeight: CGFloat = 0
    @State private var isComposerDockMounted = false
    @State private var composerHeight: CGFloat = 0
    @State private var isPlanEditorPresented = false
    @State private var hostDisplayNames: [String: String] = [:]
    @State private var livePendingPermissionIds: Set<String> = []
    @State private var isProjectPickerPresented: Bool = false
    @State private var pendingScrollTargetTurnKey: String? = nil
    @State private var rewindRequest: OrbitRewindRequest? = nil
    @State private var imageGalleryPresentation: PromptImageGalleryPresentation? = nil

    private let topHeaderInset: CGFloat
    private let isBriefingRailDockedVisible: Bool
    private let onOpenBriefingRail: (() -> Void)?
    private let onScrolledFromTopChanged: ((Bool) -> Void)?

    init(
        store: OrbitIosStore,
        topHeaderInset: CGFloat = 0,
        isBriefingRailDockedVisible: Bool = false,
        onOpenBriefingRail: (() -> Void)? = nil,
        onScrolledFromTopChanged: ((Bool) -> Void)? = nil
    ) {
        self.store = store
        self.stageState = store.stageState
        self.topHeaderInset = max(0, topHeaderInset)
        self.isBriefingRailDockedVisible = isBriefingRailDockedVisible
        self.onOpenBriefingRail = onOpenBriefingRail
        self.onScrolledFromTopChanged = onScrolledFromTopChanged
        self._coarseObserver = StateObject(wrappedValue: StreamStageCoarseObserver(stageState: store.stageState))
        self._hasTurns = State(initialValue: !(store.stageState.agentStage?.turns.isEmpty ?? true))
        self._turnActions = StateObject(wrappedValue: StageTurnActions(store: store))
    }

    private var isShowingTurnStream: Bool {
        !(store.isShowingGlobalOverview && !store.hosts.isEmpty)
            && (store.isCoreReady || store.hasDemoStageOverlay || store.isDemoChatMode)
            && (!store.hosts.isEmpty || store.hasDemoStageOverlay || store.isDemoChatMode)
            && hasTurns
    }

    private var effectiveTopInset: CGFloat {
        topHeaderInset + topChromeHeight
    }

    private var sessionKey: StageSessionKey {
        StageSessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
    }

    private var trailingDockClearance: CGFloat {
        guard showFloatingComposerDock && isComposerDockMounted else { return 0 }
        // Reserve 56pt above the composer dock so both the compact bottom feather veil (28-44pt)
        // and the 48pt Jump-to-Bottom FAB never obscure StageActivityWaveView or the final row.
        return OrbitDockLayoutLogic.computeTrailingDockClearance(dockHeight: bottomDockHeight, veilHeight: 56)
    }

    private var showFloatingComposerDock: Bool {
        !store.isShowingGlobalOverview
            && !store.isShowingPersonalAgentSetup
            && (!store.hosts.isEmpty || store.hasDemoStageOverlay || store.isDemoChatMode)
    }

    private var hasTopPinnedChromeContainer: Bool {
        (!store.hosts.isEmpty && !store.isShowingGlobalOverview && !store.isShowingPersonalAgentSetup)
            || store.isStageFindBarVisible
    }

    /// Coarse digest of store-side inputs to `stageActivityWaveState` so `StageTurnStreamView`
    /// refreshes the activity wave when host/goal/permission state changes without recalculating
    /// on 30Hz prose token deltas.
    private var storeActivityWaveDigest: Int {
        var hasher = Hasher()
        hasher.combine(store.selectedHostId)
        hasher.combine(store.selectedAgentId)
        hasher.combine(store.isDraftNewSession)
        hasher.combine(store.activeAgent?.isForegroundRunning)
        hasher.combine(store.activeAgent?.isBackgroundWaiting)
        hasher.combine(store.activeAgent?.isAwaitingPermission)
        hasher.combine(store.activeAgent?.hasRunningSubagents)
        hasher.combine(store.activeAgent?.hasPendingAsyncWork)
        hasher.combine(store.activeAgent?.statusLabel)
        hasher.combine(livePendingPermissionIds.count)
        hasher.combine(store.selectedHostDetail?.revision ?? 0)
        hasher.combine(store.selectedHostDetail?.agents.count ?? 0)
        hasher.combine(store.selectedHostDetail?.goalRuns.count ?? 0)
        return hasher.finalize()
    }

    /// Keyboard avoidance guard (H-61): when a foreground sheet, full-screen cover (Settings /
    /// Automations / Camera / Gallery), inspector, or popover owns the keyboard, insulate
    /// background Stage from spurious scroll jumps or keyboard resize.
    private var isForegroundModalActive: Bool {
        foregroundModalCheck()()
    }

    private func foregroundModalCheck() -> () -> Bool {
        { [store, rewindRequest = _rewindRequest, imageGalleryPresentation = _imageGalleryPresentation,
           isPlanEditorPresented = _isPlanEditorPresented, isProjectPickerPresented = _isProjectPickerPresented] in
            store.isShellModalPresented
                || store.activeSheet != nil
                || store.pendingSheetDestination != nil
                || store.subagentInspectorTarget != nil
                || store.isModelPickerPresented
                || store.renameTarget != nil
                || store.isComposerModalPresented
                || store.presentedNativeMedia != nil
                || store.presentedDirectImageGallery != nil
                || rewindRequest.wrappedValue != nil
                || imageGalleryPresentation.wrappedValue != nil
                || isPlanEditorPresented.wrappedValue
                || isProjectPickerPresented.wrappedValue
        }
    }

    /// Canvas-matching feather veil (H-19), aligned dynamically with `palette.canvas`
    /// across Light (`#FCFCFE`), Graphite Dark (`#17181E`), and Pure OLED (`#000000`).
    private var featherVeilBaseColor: Color {
        palette.canvas
    }

    private var stageCanvasStack: some View {
        ZStack(alignment: .top) {
            GeometryReader { stageGeo in
                stageViewportBody(stageHeight: stageGeo.size.height)
            }

            if hasTopPinnedChromeContainer {
                StreamStageTopChromeOverlay(
                    store: store,
                    stageState: stageState,
                    sessionKey: sessionKey,
                    isShowingTurnStream: isShowingTurnStream,
                    hasTopPinnedChromeContainer: hasTopPinnedChromeContainer,
                    topHeaderInset: topHeaderInset,
                    topChromeHeight: $topChromeHeight,
                    pendingScrollTargetTurnKey: $pendingScrollTargetTurnKey
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas.ignoresSafeArea())
        .ignoresSafeArea(isForegroundModalActive ? SafeAreaRegions.keyboard : SafeAreaRegions(), edges: .bottom)
    }

    @ViewBuilder
    private func stageViewportBody(stageHeight: CGFloat) -> some View {
        let bottomClearance = trailingDockClearance
        let isDockVisible = showFloatingComposerDock && isComposerDockMounted
        let viewportLayout = store.resolvedViewportLayout
        let isTabletop = viewportLayout.layoutClass == .duoTabletop
        let isLowerHalfDocked = isTabletop && viewportLayout.tabletopComposerPlacement == .lowerHalfDocked
        let isLiftedAboveCrease = isTabletop && viewportLayout.tabletopComposerPlacement == .liftedAboveCrease

        let tabletopUpperHeight: CGFloat = isLowerHalfDocked
            ? min(
                stageHeight,
                CGFloat(viewportLayout.tabletopUpperPaneHeight ?? Double(stageHeight * 0.5))
            )
            : stageHeight
        let tabletopHingeHeight: CGFloat = isLowerHalfDocked ? CGFloat(viewportLayout.horizontalHingeHeight) : 0
        let tabletopLowerDeckHeight: CGFloat = isLowerHalfDocked
            ? max(0, stageHeight - tabletopUpperHeight)
            : 0
        let tabletopLiftClearance: CGFloat = {
            guard isLiftedAboveCrease,
                  let effectiveUpper = viewportLayout.tabletopEffectiveUpperPaneHeight else {
                return 0
            }
            return max(0, stageHeight - CGFloat(effectiveUpper))
        }()
        let stageBottomExternalPadding: CGFloat = isLowerHalfDocked ? tabletopLowerDeckHeight : 0
        let stageScrollBottomInset: CGFloat = isLowerHalfDocked
            ? 12
            : (bottomClearance + tabletopLiftClearance)

        ZStack(alignment: .bottom) {
            stageContent(
                topInset: effectiveTopInset,
                bottomInset: stageScrollBottomInset,
                isTabletopLowerHalfDocked: isLowerHalfDocked
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, stageBottomExternalPadding)

            if isDockVisible {
                StreamStageFloatingDockView(
                    store: store,
                    sessionKey: sessionKey,
                    stageHeight: stageHeight,
                    effectiveTopInset: effectiveTopInset,
                    isShowingTurnStream: isShowingTurnStream,
                    showFloatingComposerDock: showFloatingComposerDock,
                    isLowerHalfDocked: isLowerHalfDocked,
                    tabletopHingeHeight: tabletopHingeHeight,
                    tabletopLowerDeckHeight: tabletopLowerDeckHeight,
                    tabletopLiftClearance: tabletopLiftClearance,
                    featherVeilBaseColor: featherVeilBaseColor,
                    bottomDockHeight: $bottomDockHeight,
                    composerHeight: $composerHeight,
                    isPlanEditorPresented: $isPlanEditorPresented
                )
            }
        }
    }

    @ViewBuilder
    private func stageContent(
        topInset: CGFloat,
        bottomInset: CGFloat,
        isTabletopLowerHalfDocked: Bool = false
    ) -> some View {
        if store.isShowingPersonalAgentSetup && !store.hosts.isEmpty {
            PersonalAgentSetupCardView(store: store, topHeaderInset: topInset)
        } else if store.isShowingGlobalOverview && !store.hosts.isEmpty {
            GlobalOverviewView(store: store, topHeaderInset: topInset)
        } else if !store.isCoreReady && !store.hasDemoStageOverlay && !store.isDemoChatMode {
            VStack {
                Spacer()
                OrbitSpinnerRingView(color: palette.primary, size: 22)
                Spacer()
            }
            .padding(.top, topInset)
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.hosts.isEmpty && !store.hasDemoStageOverlay && !store.isDemoChatMode {
            StageUnpairedZeroStateView(
                store: store,
                topInset: topInset,
                bottomInset: bottomInset
            )
        } else if store.isDraftNewSession && !hasTurns {
            StageNewSessionZeroStateView(
                store: store,
                topInset: topInset,
                bottomInset: bottomInset,
                isProjectPickerPresented: $isProjectPickerPresented
            )
        } else if !hasTurns {
            StageEmptyOrHydratingStateView(
                store: store,
                stageState: stageState,
                topInset: topInset,
                bottomInset: bottomInset
            )
        } else {
            let isOverviewDockedOpen = store.isActiveAgentPersonalAgent
                ? isBriefingRailDockedVisible
                : (store.canShowInlineDiffInspector && store.isPadDiffInspectorVisible && store.padInspectorTab == .overview)
            let isWaveInteractive = !isOverviewDockedOpen

            StageTurnStreamView(
                stageState: stageState,
                scrollController: scrollController,
                expansionStore: expansionStore,
                turnActions: turnActions,
                sessionKey: sessionKey,
                activeAgent: store.activeAgent,
                activeCwd: store.activeCwd,
                selectedHostId: store.selectedHostId,
                isDraftNewSession: store.isDraftNewSession,
                isHostOnline: store.activeHost.map { OrbitFormatters.isHostOnline($0.connectionState) } ?? true,
                isActiveAgentTurnBusy: store.isActiveAgentTurnBusy,
                isActiveAgentStreaming: store.isActiveAgentRunning,
                stepDisplayMode: store.stepDisplayMode,
                expandAllWorkGroupsByDefault: store.expandAllWorkGroupsByDefault,
                expandFirstStepByDefault: store.expandFirstStepByDefault,
                expandFirstTurnByDefault: store.expandFirstTurnByDefault,
                livePendingPermissionIds: livePendingPermissionIds,
                hostDisplayNames: hostDisplayNames,
                storeActivityWaveDigest: storeActivityWaveDigest,
                isActivityWaveInteractive: isWaveInteractive,
                topInset: topInset,
                bottomDockHeight: isTabletopLowerHalfDocked ? 0 : bottomDockHeight,
                trailingDockClearance: bottomInset,
                showBottomVeil: !isTabletopLowerHalfDocked && showFloatingComposerDock && isComposerDockMounted,
                isForegroundModalActive: isForegroundModalActive,
                pendingScrollTargetTurnKey: $pendingScrollTargetTurnKey,
                isBottomAnchorMounted: $isBottomAnchorMounted,
                wasPinnedToBottom: $wasPinnedToBottom,
                isAutoPrefetchInFlight: $isAutoPrefetchInFlight,
                computeActivityWave: { [store] parentAgent, insights, isForegroundRunning in
                    store.stageActivityWaveState(
                        forHostId: store.selectedHostId,
                        agentId: store.selectedAgentId,
                        parentAgent: parentAgent,
                        insights: insights,
                        isForegroundRunning: isForegroundRunning
                    )?.summary
                },
                getCurrentSession: { [store] in
                    StageSessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
                },
                getKeepStageScrolledToTop: { [store] in store.keepStageScrolledToTop },
                getIsShowingGlobalOverview: { [store] in store.isShowingGlobalOverview },
                isModalActiveCheck: foregroundModalCheck(),
                onClearKeepStageScrolledToTop: { [store] in
                    store.keepStageScrolledToTop = false
                },
                onTriggerOlderPrefetch: { userInitiated in
                    triggerOlderPrefetch(userInitiated: userInitiated)
                },
                onCancelOlderPrefetch: {
                    cancelOlderPrefetch()
                },
                onPullToRefresh: { [store] in
                    await store.pullToRefreshStage()
                },
                onHapticLight: { [store] in
                    store.hapticLight()
                },
                onTapActivityWave: { [store, onOpenBriefingRail] section in
                    if store.isActiveAgentPersonalAgent {
                        store.hapticLight()
                        if let onOpenBriefingRail {
                            onOpenBriefingRail()
                        } else {
                            store.presentSheetSafely(.personalAgentBriefing)
                        }
                    } else if section == .goals {
                        store.hapticLight()
                        store.presentSheetSafely(.automations)
                    } else {
                        store.openSessionOverview(focusSection: section)
                    }
                },
                onRequestRewind: { seq, promptText in
                    rewindRequest = OrbitRewindRequest(
                        hostId: store.selectedHostId,
                        agentId: store.selectedAgentId,
                        seq: seq,
                        promptText: promptText
                    )
                },
                onOpenImageGallery: { presentation in
                    imageGalleryPresentation = presentation
                },
                onScrolledFromTopChanged: onScrolledFromTopChanged
            )
            .id(sessionKey)
        }
    }

    private func handleStageDisappear() {
        turnActions.onOpenDirectImage = nil
        cancelOlderPrefetch()
        scrollController.detachAllAndClearCallbacks()
        topChromeHeight = 0
        bottomDockHeight = 0
        composerHeight = 0
        dockMetrics?.reset()
    }

    private var stageWithCoreObservers: some View {
        stageCanvasStack
            .task(id: showFloatingComposerDock) {
                guard showFloatingComposerDock, !isComposerDockMounted else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                isComposerDockMounted = true
            }
            .onAppear {
                turnActions.onOpenDirectImage = { hostId, cwd, path in
                    imageGalleryPresentation = PromptImageGalleryPresentation(
                        items: [
                            OrbitPromptImageGalleryItem(
                                index: 0,
                                path: path,
                                label: OrbitFormatters.shortPath(path),
                                hostId: hostId,
                                cwd: cwd
                            )
                        ],
                        initialIndex: 0
                    )
                }
                updateHostDisplayNames(store.hosts)
                updateLivePermissionIds(store.cachedGlobalPendingDecisions)
                publishDockHeight()
            }
            .onReceive(coarseObserver.hasTurnsPublisher) { nextHasTurns in
                if hasTurns != nextHasTurns {
                    hasTurns = nextHasTurns
                }
            }
            .onChange(of: store.hosts) { _, nextHosts in
                updateHostDisplayNames(nextHosts)
            }
            .onChange(of: store.cachedGlobalPendingDecisions) { _, nextDecisions in
                updateLivePermissionIds(nextDecisions)
            }
    }

    private var stageWithNavigationObservers: some View {
        stageWithCoreObservers
            .onChange(of: sessionKey) {
                cancelOlderPrefetch()
                expansionStore.reset()
                rewindRequest = nil
                imageGalleryPresentation = nil
                store.presentedNativeMedia = nil
                store.presentedDirectImageGallery = nil
                if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
                if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
            }
            .onChange(of: hasTopPinnedChromeContainer) { _, visible in
                if !visible && topChromeHeight != 0 {
                    topChromeHeight = 0
                }
                publishTopChromeHeight()
            }
            .onChange(of: topChromeHeight) {
                publishTopChromeHeight()
            }
            .onChange(of: store.selectedAgentId) {
                onScrolledFromTopChanged?(false)
            }
            .onChange(of: store.selectedHostId) {
                onScrolledFromTopChanged?(false)
            }
            .onChange(of: store.isShowingGlobalOverview) { _, showing in
                if showing {
                    if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
                    if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
                }
                onScrolledFromTopChanged?(false)
            }
            .onChange(of: store.isDraftNewSession) { _, draft in
                if draft {
                    if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
                    if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
                }
                onScrolledFromTopChanged?(false)
            }
            .onChange(of: store.isShowingPersonalAgentSetup) { _, showing in
                if showing {
                    if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
                    if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
                }
            }
            .onChange(of: hasTurns) { _, nowHasTurns in
                if !nowHasTurns {
                    onScrolledFromTopChanged?(false)
                }
            }
    }

    var body: some View {
        stageWithNavigationObservers
            .onDisappear(perform: handleStageDisappear)
            .onChange(of: bottomDockHeight) { publishDockHeight() }
            .onChange(of: showFloatingComposerDock) { _, visible in
                if !visible {
                    bottomDockHeight = 0
                    composerHeight = 0
                }
                publishDockHeight()
            }
            .onChange(of: store.jumpToTurnKey) { _, turnKey in
                guard let turnKey else { return }
                store.jumpToTurnKey = nil
                pendingScrollTargetTurnKey = turnKey
            }
            .modifier(OrbitRewindConfirmationModifier(
                request: $rewindRequest,
                actions: turnActions
            ))
            .fullScreenCover(item: $imageGalleryPresentation) { presentation in
                PromptImageGalleryView(
                    presentation: presentation,
                    reader: { hostId, cwd, path in
                        await turnActions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                    },
                    onOpenFile: { path in
                        imageGalleryPresentation = nil
                        turnActions.openWorkspaceFiles(initialPath: path, line: nil, forceFileViewer: true)
                    },
                    onDismiss: {
                        imageGalleryPresentation = nil
                    }
                )
                .environment(\.orbitPalette, palette)
            }
            .background(
                Color.clear
                    .fullScreenCover(item: $store.presentedDirectImageGallery) { presentation in
                        PromptImageGalleryView(
                            presentation: presentation,
                            reader: { hostId, cwd, path in
                                await turnActions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                            },
                            onOpenFile: { path in
                                store.presentedDirectImageGallery = nil
                                turnActions.openWorkspaceFiles(initialPath: path, line: nil, forceFileViewer: true)
                            },
                            onDismiss: {
                                store.presentedDirectImageGallery = nil
                            }
                        )
                        .environment(\.orbitPalette, palette)
                    }
                    .background(
                        Color.clear
                            .fullScreenCover(item: $store.presentedNativeMedia) { presentation in
                                OrbitNativeMediaPlayerSheet(presentation: presentation) {
                                    store.presentedNativeMedia = nil
                                }
                                .environment(\.orbitPalette, palette)
                            }
                    )
            )
    }

    private func updateHostDisplayNames(_ hosts: [FfiHostCard]) {
        hostDisplayNames = Dictionary(
            hosts.map { ($0.hostId, OrbitFormatters.compactHostLabel(for: $0, in: hosts)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func updateLivePermissionIds(_ decisions: [OrbitGlobalPendingDecision]) {
        livePendingPermissionIds = Set(decisions.lazy.filter { !$0.isQuestion }.map(\.id))
    }

    private func publishDockHeight() {
        let height = showFloatingComposerDock ? bottomDockHeight : 0
        dockMetrics?.updateBottomDockHeight(height)
    }

    private func publishTopChromeHeight() {
        let height = hasTopPinnedChromeContainer ? topChromeHeight : 0
        dockMetrics?.updateTopChromeHeight(height)
    }

    // MARK: - Older-History Prefetch Control

    private func cancelOlderPrefetch() {
        autoPrefetchTask?.cancel()
        autoPrefetchTask = nil
        autoPrefetchGeneration &+= 1
        if isAutoPrefetchInFlight {
            stageState.cancelOlderTurnsLoading()
        }
        isAutoPrefetchInFlight = false
    }

    private func triggerOlderPrefetch(userInitiated: Bool) {
        let canProceed = stageState.effectiveHasOlderHistory
            && !stageState.isLoadingOlderTurns
            && !isAutoPrefetchInFlight
            && (userInitiated || (!scrollController.needsFreshUpwardScrollToPrefetch && !store.keepStageScrolledToTop))
        guard canProceed else { return }

        autoPrefetchTask?.cancel()
        autoPrefetchGeneration &+= 1
        let myGen = autoPrefetchGeneration
        let capturedSession = StageSessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
        isAutoPrefetchInFlight = true
        wasPinnedToBottom = false
        isBottomAnchorMounted = false

        let hoistedLoadGeneration = stageState.beginLoadingOlderTurns()

        autoPrefetchTask = Task { @MainActor [weak scrollController, store, stageState,
                                               autoPrefetchTask = $autoPrefetchTask,
                                               autoPrefetchGeneration = $autoPrefetchGeneration,
                                               isAutoPrefetchInFlight = $isAutoPrefetchInFlight] in
            defer {
                if !stageState.isOlderTurnsLoadingHandedOffToFallback(generation: hoistedLoadGeneration) {
                    stageState.endLoadingOlderTurns(generation: hoistedLoadGeneration)
                }
                if myGen == autoPrefetchGeneration.wrappedValue {
                    isAutoPrefetchInFlight.wrappedValue = false
                    autoPrefetchTask.wrappedValue = nil
                }
            }
            let maxTurnZeroMergeContinuations = 3
            var continuationCount = 0

            while true {
                guard myGen == autoPrefetchGeneration.wrappedValue,
                      !Task.isCancelled,
                      store.selectedHostId == capturedSession.hostId,
                      store.selectedAgentId == capturedSession.agentId else {
                    break
                }
                let result = await store.loadOlderStagePrependParity(
                    localPageSize: 20,
                    remoteEventStep: 200,
                    managedLoadingGeneration: hoistedLoadGeneration
                )
                guard myGen == autoPrefetchGeneration.wrappedValue,
                      !Task.isCancelled,
                      store.selectedHostId == capturedSession.hostId,
                      store.selectedAgentId == capturedSession.agentId else {
                    break
                }

                // If the fetched page merged completely into Turn 0 without prepending visible rows
                // and `hasOlderHistory` / `outlineProvesOlder` proves more history exists, auto-continue
                // smoothly without forcing another scroll gesture (H-10).
                if result.mergedIntoFirstTurnOnly
                    && (result.hasOlderHistory || stageState.outlineProvesOlder)
                    && continuationCount < maxTurnZeroMergeContinuations {
                    continuationCount += 1
                    continue
                }

                // Disarm after restore so resting at top never loops infinitely.
                scrollController?.needsFreshUpwardScrollToPrefetch = true
                break
            }
        }
    }
}
