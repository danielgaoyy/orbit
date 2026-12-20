import Combine
import SwiftUI

// MARK: - Isolated Turn Stream Viewport (Prevents Broad OrbitIosStore & Dock Fanout)

struct StageTurnStreamView: View {
    @ObservedObject var stageState: OrbitStageStreamState
    let scrollController: StageScrollAnchorController
    let expansionStore: StageRowExpansionStore
    let turnActions: StageTurnActions

    let sessionKey: StageSessionKey
    let activeAgent: FfiAgentCard?
    let activeCwd: String
    let selectedHostId: String?
    let isDraftNewSession: Bool
    let isHostOnline: Bool
    let isActiveAgentTurnBusy: Bool
    let isActiveAgentStreaming: Bool
    let stepDisplayMode: OrbitStepDisplayMode
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let livePendingPermissionIds: Set<String>
    let hostDisplayNames: [String: String]
    let storeActivityWaveDigest: Int
    let isActivityWaveInteractive: Bool
    let topInset: CGFloat
    let bottomDockHeight: CGFloat
    let trailingDockClearance: CGFloat
    let showBottomVeil: Bool
    let isForegroundModalActive: Bool

    @Binding var pendingScrollTargetTurnKey: String?
    @Binding var isBottomAnchorMounted: Bool
    @Binding var wasPinnedToBottom: Bool
    @Binding var isAutoPrefetchInFlight: Bool

    let computeActivityWave: (FfiAgentCard?, FfiSessionInsights?, Bool) -> OrbitStageActivitySummary?
    let getCurrentSession: () -> StageSessionKey
    let getKeepStageScrolledToTop: () -> Bool
    let getIsShowingGlobalOverview: () -> Bool
    let isModalActiveCheck: () -> Bool
    let onClearKeepStageScrolledToTop: () -> Void
    let onTriggerOlderPrefetch: (Bool) -> Void
    let onCancelOlderPrefetch: () -> Void
    let onPullToRefresh: () async -> Void
    let onHapticLight: () -> Void
    let onTapActivityWave: (OrbitStageActivityPrimarySection) -> Void
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void
    let onScrolledFromTopChanged: ((Bool) -> Void)?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDebouncedOlderSpinner = false
    @State private var scrollOwnerToken: UInt64 = 0
    @State private var previousOldestLoadedSeq: UInt64 = 0
    @State private var cachedActivityWaveSummary: OrbitStageActivitySummary? = nil

    private let bottomAnchorId = "bottom_anchor"

    private var usesNativeScrollContentMargins: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    private struct RowProjectionInput: Equatable {
        let running: Bool
        let activeTurnKey: String?
        let status: String?
        let hasBackgroundTasks: Bool
        let stepDisplayMode: OrbitStepDisplayMode
        let isPersonalAgentSession: Bool
    }

    private struct ActivityWaveSyncKey: Equatable {
        let sessionKey: StageSessionKey
        let activityWaveVersion: UInt64
        let storeDigest: Int
        let isLatestTurnActive: Bool
        let isDraftNewSession: Bool
    }

    private var isLatestTurnActive: Bool {
        activeAgent?.isForegroundRunning == true && !(stageState.agentStage?.turns.isEmpty ?? true)
    }

    private var rowProjectionInput: RowProjectionInput {
        let running = isLatestTurnActive
        let hasLiveBg = stageState.agentStage?.insights.backgroundTasks.contains(where: { $0.status == .running }) ?? false
        return RowProjectionInput(
            running: running,
            activeTurnKey: stageState.activeTurnKey,
            status: running ? activeAgent?.statusLabel : nil,
            hasBackgroundTasks: running && hasLiveBg,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: activeAgent?.isPersonalRouter == true
        )
    }

    private var activityWaveSyncKey: ActivityWaveSyncKey {
        ActivityWaveSyncKey(
            sessionKey: sessionKey,
            activityWaveVersion: stageState.activityWaveVersion,
            storeDigest: storeActivityWaveDigest,
            isLatestTurnActive: isLatestTurnActive,
            isDraftNewSession: isDraftNewSession
        )
    }

    private var delegatedPromptContext: StageDelegatedPromptContext {
        let agent = activeAgent ?? stageState.agentStage?.agent
        guard let rawParentId = agent?.parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawParentId.isEmpty else {
            return .none
        }
        let rawParentHost = agent?.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parentHostId = (rawParentHost?.isEmpty == false) ? rawParentHost : selectedHostId
        let parentTitle = turnActions.resolveDirectiveSourceTitle(
            hostId: parentHostId,
            agentId: rawParentId,
            explicitTitle: nil
        )
        return StageDelegatedPromptContext(
            isProviderSubagent: false,
            parentHostId: parentHostId,
            parentAgentId: rawParentId,
            parentTitle: parentTitle
        )
    }

    private func updateRowProjection(_ input: RowProjectionInput) {
        stageState.updateCachedFlattenedRows(
            isLatestTurnActive: input.running,
            activeTurnKey: input.activeTurnKey,
            agentStatusLabel: input.status,
            hasLiveBackgroundTasks: input.hasBackgroundTasks,
            stepDisplayMode: input.stepDisplayMode,
            isPersonalAgentSession: input.isPersonalAgentSession
        )
    }

    private func recomputeActivityWave() {
        let next: OrbitStageActivitySummary? = isDraftNewSession
            ? nil
            : computeActivityWave(
                activeAgent ?? stageState.agentStage?.agent,
                stageState.agentStage?.insights,
                isLatestTurnActive
            )
        if cachedActivityWaveSummary != next {
            cachedActivityWaveSummary = next
        }
    }

    private func showScrollToBottomPill(totalHeight: CGFloat) -> Bool {
        let effectivelyUnpinned = !wasPinnedToBottom
            || (!isBottomAnchorMounted && !scrollController.isBottomSeekActive && !scrollController.hasPendingBottomFollow)
        guard effectivelyUnpinned else { return false }
        return OrbitDockLayoutLogic.computeScrollToBottomPillVisibility(
            hasRows: !stageState.cachedFlattenedRows.isEmpty,
            isBottomAnchorMounted: isBottomAnchorMounted,
            unobscuredViewportHeight: OrbitDockLayoutLogic.computeUnobscuredStageViewportHeight(
                totalHeight: max(0, totalHeight - topInset),
                dockHeight: bottomDockHeight
            ),
            minimumViewportHeight: 60
        )
    }

    var body: some View {
        let rows = stageState.cachedFlattenedRows
        let rowsVersion = stageState.rowsVersion
        let hasOlderHistory = stageState.effectiveHasOlderHistory
        let isLoadingOlder = stageState.isLoadingOlderTurns
        let actionsOwner = turnActions
        let disclosureHandler = OrbitManualDisclosureHandler(owner: actionsOwner) { [weak actionsOwner] expanding in
            actionsOwner?.notifyManualDisclosureToggle(expanding: expanding)
        }
        let currentProjectionInput = rowProjectionInput
        let currentWaveSyncKey = activityWaveSyncKey

        GeometryReader { outerGeo in
            let shouldShowJumpToBottom = showScrollToBottomPill(totalHeight: outerGeo.size.height)
            let fabBottomPadding: CGFloat = showBottomVeil && bottomDockHeight > 0 ? bottomDockHeight + 8 : 12
            let contentTopPadding: CGFloat = topInset + OrbitSpacing.md
            let bottomAnchorHeight: CGFloat = usesNativeScrollContentMargins
                ? OrbitSpacing.sm
                : OrbitSpacing.sm + trailingDockClearance

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    StageFlattenedRowsList(
                        sessionKey: sessionKey,
                        rows: rows,
                        rowsVersion: rowsVersion,
                        activeCwd: activeCwd,
                        selectedHostId: selectedHostId,
                        isHostOnline: isHostOnline,
                        isActiveAgentTurnBusy: isActiveAgentTurnBusy,
                        expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
                        expandFirstStepByDefault: expandFirstStepByDefault,
                        expandFirstTurnByDefault: expandFirstTurnByDefault,
                        livePendingPermissionIds: livePendingPermissionIds,
                        hostDisplayNames: hostDisplayNames,
                        delegatedPromptContext: delegatedPromptContext,
                        activityWaveSummary: cachedActivityWaveSummary,
                        isActivityWaveInteractive: isActivityWaveInteractive,
                        hasOlderHistory: hasOlderHistory,
                        isLoadingOlderTurns: isLoadingOlder,
                        topPadding: contentTopPadding,
                        bottomAnchorHeight: bottomAnchorHeight,
                        bottomAnchorId: bottomAnchorId,
                        actions: turnActions,
                        expansionStore: expansionStore,
                        scrollController: scrollController,
                        onLoadEarlier: {
                            onTriggerOlderPrefetch(true)
                        },
                        onTapActivityWave: onTapActivityWave,
                        onRequestRewind: onRequestRewind,
                        onOpenImageGallery: onOpenImageGallery
                    )
                    .equatable()
                }
                .environment(\.orbitManualDisclosureHandler, disclosureHandler)
                .modifier(StageScrollInsetsModifier(top: topInset, bottom: trailingDockClearance))
                .modifier(
                    StageScrollObserverModifier(
                        controller: scrollController,
                        onScrolledFromTopChanged: onScrolledFromTopChanged
                    )
                )
                .frame(width: outerGeo.size.width, height: outerGeo.size.height)
                .accessibilityIdentifier("orbit.stage.scrollView")
                .orbitSoftScrollEdgeEffect()
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    scrollController.isPullToRefreshActive = true
                    scrollController.cancelPrependRestore()
                    defer { scrollController.isPullToRefreshActive = false }
                    await onPullToRefresh()
                }
                .onAppear {
                    updateRowProjection(currentProjectionInput)
                    recomputeActivityWave()
                    previousOldestLoadedSeq = stageState.oldestLoadedSeq
                    scrollOwnerToken = scrollController.claimOwnership(forSessionId: sessionKey.ownershipId)
                    configureScrollControllerCallbacks(proxy: proxy)
                    scrollToInitialPosition(proxy: proxy)
                }
                .onChange(of: currentProjectionInput) { _, nextInput in
                    updateRowProjection(nextInput)
                }
                .onChange(of: currentWaveSyncKey) {
                    recomputeActivityWave()
                }
                .onChange(of: sessionKey) { _, _ in
                    previousOldestLoadedSeq = stageState.oldestLoadedSeq
                }
                .onDisappear {
                    if scrollController.releaseOwnershipAndClearCallbacks(ifOwnerToken: scrollOwnerToken) {
                        onCancelOlderPrefetch()
                        turnActions.onManualDisclosureToggle = nil
                    }
                }
                .onChange(of: outerGeo.size.height) { previousHeight, height in
                    if height < previousHeight {
                        // Keep automatic viewport shrink compensation non-animated so it stays locked 1:1
                        // instead of competing with delayed follow retries.
                        scheduleBottomFollow(proxy: proxy, animated: false)
                    }
                    scrollController.checkViewportAfterLayout()
                }
                .onChange(of: bottomDockHeight) { previousHeight, height in
                    if OrbitDockLayoutLogic.shouldRestoreBottomAnchorAfterDockGrowth(
                        wasPinnedToBottom: wasPinnedToBottom,
                        oldDockHeight: previousHeight,
                        newDockHeight: height
                    ) {
                        scheduleBottomFollow(proxy: proxy, animated: false)
                    }
                    scrollController.checkViewportAfterLayout()
                }
                .onReceive(stageState.$prependCommitVersion.removeDuplicates().dropFirst()) { _ in
                    restoreReadingAnchor(proxy: proxy)
                }
                .onReceive(stageState.$oldestLoadedSeq.removeDuplicates()) { seq in
                    // Track `previousOldestLoadedSeq` explicitly instead of relying on `@Published` `willSet` lag.
                    let prev = previousOldestLoadedSeq
                    previousOldestLoadedSeq = seq
                    if prev > 0 && seq > 0 && seq < prev {
                        restoreReadingAnchor(proxy: proxy)
                    }
                }
                .onChange(of: pendingScrollTargetTurnKey) { _, targetKey in
                    guard let key = targetKey else { return }
                    pendingScrollTargetTurnKey = nil
                    wasPinnedToBottom = false
                    scrollController.cancelBottomFollow()
                    scrollController.cancelPrependRestore()
                    let targetRowId = OrbitStageRowBuilder.firstRowId(forTurnKey: key, in: stageState.cachedFlattenedRows) ?? key
                    let anim: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)
                    withAnimation(anim) {
                        proxy.scrollTo(targetRowId, anchor: .center)
                    }
                }
                .onChange(of: stageState.agentStage?.latestSeq) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onReceive(stageState.$userPromptSubmittedVersion.dropFirst()) { _ in
                    onClearKeepStageScrolledToTop()
                    onCancelOlderPrefetch()
                    wasPinnedToBottom = true
                    isBottomAnchorMounted = true
                    scrollController.startJumpToBottom(animated: !reduceMotion) {
                        if !scrollController.hasVisibleTailContent,
                           let lastRowId = stageState.cachedFlattenedRows.last?.id {
                            proxy.scrollTo(lastRowId, anchor: .bottom)
                        }
                        proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                    }
                }
                .onChange(of: rowsVersion) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: rows.last?.id) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: cachedActivityWaveSummary) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: isForegroundModalActive) { _, active in
                    if active { scrollController.cancelBottomFollow() }
                    else { scheduleBottomFollow(proxy: proxy) }
                }
                // Subtle canvas-matching bottom feather veil overlaid directly on the scrolling transcript
                // so messages dissolve smoothly into the floating composer dock without a dead layout gap.
                .overlay(alignment: .bottom) {
                    if showBottomVeil {
                        LinearGradient(
                            stops: shouldShowJumpToBottom
                                ? [
                                    .init(color: palette.canvas.opacity(0.0), location: 0.0),
                                    .init(color: palette.canvas.opacity(0.55), location: 0.52),
                                    .init(color: palette.canvas, location: 1.0)
                                ]
                                : [
                                    .init(color: palette.canvas.opacity(0.0), location: 0.0),
                                    .init(color: palette.canvas, location: 1.0)
                                ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: shouldShowJumpToBottom ? 44 : 28)
                        .padding(.bottom, bottomDockHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .animation(
                            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                            value: shouldShowJumpToBottom
                        )
                    }
                }
                // Subtle non-layout-shifting top loading pill below floating header & pinned chrome (H-10).
                // Debounced by 150ms so instant local cached page prepends never cause a brief flicker.
                .overlay(alignment: .top) {
                    ZStack {
                        if showDebouncedOlderSpinner {
                            HStack(spacing: 6) {
                                OrbitSpinnerRingView(color: palette.fgSecondary, size: 13)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Loading earlier messages…"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(minHeight: 28)
                            .orbitGlassSurface(
                                in: Capsule(),
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.borderDefault,
                                fallbackShadowOpacity: palette.isDark ? 0.22 : 0.08
                            )
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .opacity.combined(with: .scale(scale: 0.92, anchor: .top))
                            )
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("orbit.stage.loadingOlderSpinner")
                        }
                    }
                    .padding(.top, topInset + OrbitSpacing.sm)
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                        value: showDebouncedOlderSpinner
                    )
                    .task(id: stageState.isLoadingOlderTurns) {
                        if stageState.isLoadingOlderTurns {
                            do {
                                try await Task.sleep(nanoseconds: 150_000_000)
                            } catch {
                                return
                            }
                            guard !Task.isCancelled, stageState.isLoadingOlderTurns else { return }
                            showDebouncedOlderSpinner = true
                        } else {
                            showDebouncedOlderSpinner = false
                        }
                    }
                }
                // Pure iOS-native Liquid Glass Jump-to-Bottom circular button (animation kept inside
                // bottom padding so dock height changes reposition immediately instead of flying vertically).
                .overlay(alignment: .bottom) {
                    ZStack {
                        if shouldShowJumpToBottom {
                            StageJumpToBottomButton(
                                isStreaming: isActiveAgentStreaming,
                                reduceMotion: reduceMotion
                            ) {
                                onHapticLight()
                                onClearKeepStageScrolledToTop()
                                onCancelOlderPrefetch()
                                wasPinnedToBottom = true
                                isBottomAnchorMounted = true
                                scrollController.startJumpToBottom(animated: !reduceMotion) {
                                    if !scrollController.hasVisibleTailContent,
                                       let lastRowId = stageState.cachedFlattenedRows.last?.id {
                                        proxy.scrollTo(lastRowId, anchor: .bottom)
                                    }
                                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                                }
                            }
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .opacity.combined(with: .scale(scale: 0.88))
                            )
                            .accessibilityLabel(
                                isActiveAgentStreaming
                                    ? OrbitL10n.tr("Scroll to Streaming Output")
                                    : OrbitL10n.tr("Scroll to Latest Turn")
                            )
                        }
                    }
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                        value: shouldShowJumpToBottom
                    )
                    .padding(.bottom, fabBottomPadding)
                }
            }
        }
    }

    private func configureScrollControllerCallbacks(proxy: ScrollViewProxy) {
        let canPrefetch = { [weak scrollController, stageState,
                             isAutoPrefetchInFlight = $isAutoPrefetchInFlight,
                             getKeepStageScrolledToTop] in
            guard let scrollController else { return false }
            return stageState.effectiveHasOlderHistory
                && !stageState.isLoadingOlderTurns
                && !isAutoPrefetchInFlight.wrappedValue
                && !scrollController.needsFreshUpwardScrollToPrefetch
                && !getKeepStageScrolledToTop()
        }
        scrollController.canCheckPrefetch = canPrefetch
        scrollController.onShouldCheckPrefetch = { [onTriggerOlderPrefetch] in
            onTriggerOlderPrefetch(false)
        }
        scrollController.onUserScrolledUp = { [wasPinnedToBottom = $wasPinnedToBottom] in
            if wasPinnedToBottom.wrappedValue {
                wasPinnedToBottom.wrappedValue = false
            }
        }
        scrollController.onNearBottomChanged = { [weak scrollController,
                                                  isBottomAnchorMounted = $isBottomAnchorMounted,
                                                  wasPinnedToBottom = $wasPinnedToBottom,
                                                  getKeepStageScrolledToTop] nearBottom, interacting in
            if isBottomAnchorMounted.wrappedValue != nearBottom {
                isBottomAnchorMounted.wrappedValue = nearBottom
            }
            if getKeepStageScrolledToTop() {
                if wasPinnedToBottom.wrappedValue { wasPinnedToBottom.wrappedValue = false }
            } else if nearBottom && !interacting && !wasPinnedToBottom.wrappedValue {
                if scrollController?.shouldAutoRepinAtBottom ?? true {
                    wasPinnedToBottom.wrappedValue = true
                }
            } else if !nearBottom && !interacting && wasPinnedToBottom.wrappedValue {
                let activelySeeking = (scrollController?.isBottomSeekActive ?? false)
                    || (scrollController?.hasPendingBottomFollow ?? false)
                if !activelySeeking {
                    wasPinnedToBottom.wrappedValue = false
                }
            }
        }
        scrollController.onContentHeightChanged = bottomFollowCallback(proxy: proxy, animated: false, initial: false)
        turnActions.onManualDisclosureToggle = { [weak scrollController] expanding in
            scrollController?.suppressBottomFollowForManualDisclosure(expanding: expanding)
        }
        if #available(iOS 18.0, *) {
            scrollController.onScrolledFromTopChanged = nil
        } else {
            scrollController.onScrolledFromTopChanged = onScrolledFromTopChanged
        }
    }

    private func restoreReadingAnchor(proxy: ScrollViewProxy) {
        guard !wasPinnedToBottom,
              !scrollController.isPullToRefreshActive,
              let stage = stageState.agentStage else { return }
        let current = getCurrentSession()
        guard stage.hostId == current.hostId,
              stage.agent?.agentId == current.agentId else { return }
        scrollController.restoreAfterCommittedPrepend(
            survivingRows: { [stageState, getCurrentSession] rowId in
                getCurrentSession() == current && stageState.cachedRowIndexById[rowId] != nil
            },
            mountRow: { proxy.scrollTo($0, anchor: .top) }
        )
    }

    private func scrollToInitialPosition(proxy: ScrollViewProxy) {
        let shouldPin = !getKeepStageScrolledToTop()
        wasPinnedToBottom = shouldPin
        isBottomAnchorMounted = shouldPin
        if shouldPin {
            scrollController.startJumpToBottom(animated: false) {
                if !scrollController.hasVisibleTailContent,
                   let lastRowId = stageState.cachedFlattenedRows.last?.id {
                    proxy.scrollTo(lastRowId, anchor: .bottom)
                }
                proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            }
        } else {
            proxy.scrollTo("top_anchor", anchor: .top)
        }
    }

    private func scheduleBottomFollow(proxy: ScrollViewProxy, animated: Bool = false, initial: Bool = false) {
        bottomFollowCallback(proxy: proxy, animated: animated, initial: initial)()
    }

    private func bottomFollowCallback(proxy: ScrollViewProxy, animated: Bool, initial: Bool) -> () -> Void {
        { [weak scrollController, stageState, reduceMotion, bottomAnchorId,
           wasPinnedToBottom = $wasPinnedToBottom, isAutoPrefetchInFlight = $isAutoPrefetchInFlight,
           getCurrentSession, getKeepStageScrolledToTop, getIsShowingGlobalOverview, isModalActiveCheck] in
            guard let scrollController, wasPinnedToBottom.wrappedValue,
                  !getKeepStageScrolledToTop(), !isAutoPrefetchInFlight.wrappedValue else { return }
            let scope = getCurrentSession()
            scrollController.scheduleBottomFollow(animated: animated, initial: initial) { [weak scrollController] animate, generation in
                guard let scrollController, getCurrentSession() == scope,
                      wasPinnedToBottom.wrappedValue, !getKeepStageScrolledToTop(),
                      !isAutoPrefetchInFlight.wrappedValue, !stageState.isLoadingOlderTurns,
                      !getIsShowingGlobalOverview(), !isModalActiveCheck(), !scrollController.isUserScrollInteracting,
                      !scrollController.isBottomFollowSuppressedForDisclosure,
                      !scrollController.isBottomSeekActive,
                      (animate || !scrollController.isUserJumpToBottomInFlight),
                      !scrollController.isAlreadyFlushAtBottom
                else { return }
                // Automatic bottom follow stays non-animated so it never conflicts with follow-up geometry
                // retries; explicit animated scrolls remain gated by `animate`.
                withAnimation(animate && !reduceMotion ? OrbitMotion.overlay : nil) {
                    if !scrollController.hasVisibleTailContent,
                       let lastRowId = stageState.cachedFlattenedRows.last?.id {
                        proxy.scrollTo(lastRowId, anchor: .bottom)
                    }
                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                }
                // Secondary safety check when initial LazyVStack layout lands in estimated space
                // OR when a tall streaming tail grows after the first scroll pass.
                if (initial && !scrollController.hasVisibleTailContent) || !scrollController.isAlreadyFlushAtBottom {
                    scrollController.scheduleBottomFollowRetry(
                        generation: generation,
                        delayNanoseconds: animate ? 220_000_000 : 120_000_000
                    ) { [weak scrollController] retryGeneration in
                        guard let scrollController,
                              getCurrentSession() == scope,
                              wasPinnedToBottom.wrappedValue,
                              !getKeepStageScrolledToTop(),
                              !isAutoPrefetchInFlight.wrappedValue,
                              !stageState.isLoadingOlderTurns,
                              !getIsShowingGlobalOverview(),
                              !isModalActiveCheck(),
                              !scrollController.isBottomFollowSuppressedForDisclosure,
                              OrbitStageDisclosureScrollLogic.isValidFollowRetry(
                                  scheduledGeneration: retryGeneration,
                                  currentGeneration: scrollController.currentBottomFollowGeneration,
                                  isBottomSeekActive: scrollController.isBottomSeekActive,
                                  isUserInteracting: scrollController.isUserScrollInteracting,
                                  hasVisibleTailContent: scrollController.hasVisibleTailContent,
                                  isFlushAtBottom: scrollController.isAlreadyFlushAtBottom
                              ) else { return }
                        if !scrollController.hasVisibleTailContent,
                           let lastRowId = stageState.cachedFlattenedRows.last?.id {
                            proxy.scrollTo(lastRowId, anchor: .bottom)
                        }
                        proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                        scrollController.checkViewportAfterLayout()
                    }
                }
            }
        }
    }
}

private struct StageFlattenedRowsList: View, Equatable {
    let sessionKey: StageSessionKey
    let rows: [StageDisplayRow]
    let rowsVersion: UInt64
    let activeCwd: String
    let selectedHostId: String?
    let isHostOnline: Bool
    let isActiveAgentTurnBusy: Bool
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let livePendingPermissionIds: Set<String>
    let hostDisplayNames: [String: String]
    let delegatedPromptContext: StageDelegatedPromptContext
    let activityWaveSummary: OrbitStageActivitySummary?
    let isActivityWaveInteractive: Bool
    let hasOlderHistory: Bool
    let isLoadingOlderTurns: Bool
    let topPadding: CGFloat
    let bottomAnchorHeight: CGFloat
    let bottomAnchorId: String
    let actions: StageTurnActions
    let expansionStore: StageRowExpansionStore
    let scrollController: StageScrollAnchorController
    let onLoadEarlier: () -> Void
    let onTapActivityWave: (OrbitStageActivityPrimarySection) -> Void
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: StageFlattenedRowsList, rhs: StageFlattenedRowsList) -> Bool {
        lhs.sessionKey == rhs.sessionKey
            && lhs.selectedHostId == rhs.selectedHostId
            && lhs.activeCwd == rhs.activeCwd
            && lhs.isHostOnline == rhs.isHostOnline
            && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
            && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
            && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
            && lhs.expandFirstTurnByDefault == rhs.expandFirstTurnByDefault
            && lhs.hasOlderHistory == rhs.hasOlderHistory
            && lhs.isLoadingOlderTurns == rhs.isLoadingOlderTurns
            && lhs.topPadding == rhs.topPadding
            && lhs.bottomAnchorHeight == rhs.bottomAnchorHeight
            && lhs.bottomAnchorId == rhs.bottomAnchorId
            && lhs.expansionStore === rhs.expansionStore
            && lhs.scrollController === rhs.scrollController
            && lhs.livePendingPermissionIds == rhs.livePendingPermissionIds
            && lhs.hostDisplayNames == rhs.hostDisplayNames
            && lhs.delegatedPromptContext == rhs.delegatedPromptContext
            && lhs.activityWaveSummary == rhs.activityWaveSummary
            && lhs.isActivityWaveInteractive == rhs.isActivityWaveInteractive
            && lhs.rowsVersion == rhs.rowsVersion
            && lhs.rows.count == rhs.rows.count
    }

    var body: some View {
        let hasMultipleHosts = hostDisplayNames.count > 1
        let rewindHandler = onRequestRewind
        let galleryHandler = onOpenImageGallery

        LazyVStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: topPadding)
                .id("top_anchor")
                .accessibilityHidden(true)

            if hasOlderHistory {
                Button {
                    OrbitHaptics.trigger(.selection)
                    onLoadEarlier()
                } label: {
                    Text(OrbitL10n.tr("Load earlier messages"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isLoadingOlderTurns ? 0 : 1)
                .disabled(isLoadingOlderTurns)
                .accessibilityHidden(isLoadingOlderTurns)
                .accessibilityIdentifier("orbit.stage.loadEarlierButton")
            }

            ForEach(rows, id: \.id) { row in
                StageDisplayRowView(
                    row: row,
                    activeCwd: activeCwd,
                    selectedHostId: selectedHostId,
                    isHostOnline: isHostOnline,
                    isActiveAgentTurnBusy: isActiveAgentTurnBusy,
                    expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
                    expandFirstStepByDefault: expandFirstStepByDefault,
                    expandFirstTurnByDefault: expandFirstTurnByDefault,
                    isPermissionLive: row.permissionContext.map { context in
                        let host = context.childHostId ?? selectedHostId ?? ""
                        return livePendingPermissionIds.contains(
                            "\(host)::\(context.childAgentId)::\(context.permissionRequestId)"
                        )
                    } ?? false,
                    hostName: row.isPersonalAgentReport && hasMultipleHosts
                        ? (row.reportSourceHostId ?? selectedHostId).flatMap { hostDisplayNames[$0] }
                        : nil,
                    delegatedPromptContext: delegatedPromptContext,
                    livePendingPermissionIds: livePendingPermissionIds,
                    actions: actions,
                    expansionStore: expansionStore,
                    onRequestRewind: rewindHandler,
                    onOpenImageGallery: galleryHandler
                )
                .equatable()
                .id(row.id)
                .background(StageRowPositionMarker(rowId: row.id, controller: scrollController).equatable())
            }

            if let wave = activityWaveSummary {
                StageActivityWaveView(
                    summary: wave,
                    isInteractive: isActivityWaveInteractive,
                    onTap: isActivityWaveInteractive ? { onTapActivityWave(wave.primarySection) } : nil
                )
                .equatable()
                .id("stage_activity_wave")
                .background(StageRowPositionMarker(rowId: "stage_activity_wave", controller: scrollController).equatable())
                .transaction { $0.animation = nil }
            } else if isActiveAgentTurnBusy {
                // Reserve calm tail space while foreground execution suppresses non-blocking wave,
                // matching Desktop `StageActivityWave` (`32px`) so foreground -> idle/timer transitions
                // do not jump `bottom_anchor` vertically.
                Color.clear
                    .frame(height: 36)
                    .id("stage_activity_wave_placeholder")
                    .accessibilityHidden(true)
            }

            Color.clear
                .frame(height: bottomAnchorHeight)
                .id(bottomAnchorId)
                .background(StageRowPositionMarker(rowId: bottomAnchorId, controller: scrollController).equatable())
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .background(StageScrollViewBridge(controller: scrollController, sessionKey: sessionKey).equatable())
    }
}
