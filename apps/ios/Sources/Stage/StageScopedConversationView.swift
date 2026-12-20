import SwiftUI

// MARK: - Shared Scoped Stage Conversation Stream (Main-Stage Parity for Subagents)

private struct ScopedScrollPhaseObserverModifier: ViewModifier {
    @Binding var isInteracting: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase in
                let interacting = phase == .interacting || phase == .decelerating
                if isInteracting != interacting {
                    isInteracting = interacting
                }
            }
        } else {
            content
        }
    }
}

/// Reusable conversation stream viewport shared by secondary viewports (`SubagentInspectorSheet`)
/// so subagents render with the exact same `OrbitStageRowBuilder.flatten` + `StageDisplayRowView`
/// pipeline as the main `StreamStageView` (matching Desktop `SidePanelTurnList` / `SubagentTab`).
struct StageScopedConversationView: View {
    @ObservedObject var store: OrbitIosStore
    let scopeKey: String
    let turns: [FfiStageTurn]
    let contentRevisionToken: String
    let hostId: String
    let agentId: String
    let activeCwd: String
    let isLatestTurnActive: Bool
    let agentStatusLabel: String?
    let hasLiveBackgroundTasks: Bool
    let isHostOnline: Bool
    let allowInterrupt: Bool
    let bottomInset: CGFloat
    var delegatedPromptContext: StageDelegatedPromptContext = .none
    var activityWave: OrbitStageActivitySummary? = nil
    var onTapActivityWave: (() -> Void)? = nil
    var onQuoteIntoSteer: ((String) -> Void)? = nil
    var onNavigateAgent: ((String, String) -> Void)? = nil

    @StateObject private var expansionStore = StageRowExpansionStore()
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isUserDragging: Bool = false
    @State private var isScrollPhaseInteracting: Bool = false
    @State private var isBottomAnchorVisible: Bool = true
    @State private var wasPinnedToBottom: Bool = true
    @State private var suppressAutoFollowUntilUptime: TimeInterval = 0
    @State private var suppressAutoFollowIsExpansion: Bool = false
    @State private var imageGalleryPresentation: PromptImageGalleryPresentation? = nil
    @State private var filePreviewRequest: ScopedStageFilePreviewRequest? = nil
    @State private var flattenedRows: [StageDisplayRow] = []
    @State private var cachedProjectionKey: String = ""
    @State private var cachedPendingPermissionIds: Set<String> = []
    @State private var cachedPermissionsKey: [String] = []
    @State private var cachedHostDisplayNames: [String: String] = [:]
    @State private var cachedHostsKey: [String] = []
    @State private var cachedActions: StageTurnActions? = nil
    @State private var cachedActionsScopeKey: String = ""
    @State private var initialScrollTask: Task<Void, Never>? = nil
    @State private var coalescedFollowTask: Task<Void, Never>? = nil

    private let bottomAnchorId = "scoped_stage_bottom_anchor"

    private var projectionKey: String {
        "\(scopeKey)|\(contentRevisionToken)|\(isLatestTurnActive)|\(agentStatusLabel ?? "")|\(hasLiveBackgroundTasks)|\(store.stepDisplayMode.rawValue)|\(turns.count)"
    }

    private var permissionsKey: [String] {
        store.cachedGlobalPendingDecisions.compactMap { $0.isQuestion ? nil : $0.id }
    }

    private var hostsKey: [String] {
        store.hosts.map { "\($0.hostId)|\($0.displayName)|\($0.hostname)|\($0.customDirectEndpoint ?? "")" }
    }

    private var actionsScopeKey: String {
        "\(hostId)::\(agentId)::\(activeCwd)::\(allowInterrupt)::\(onQuoteIntoSteer != nil)::\(onNavigateAgent != nil)"
    }

    private func computeHostDisplayNames() -> [String: String] {
        let allHosts = store.hosts
        return Dictionary(
            allHosts.map { host in
                (host.hostId, OrbitFormatters.compactHostLabel(for: host, in: allHosts))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    @MainActor
    private func buildActions() -> StageTurnActions {
        StageTurnActions(
            store: store,
            scopedHostId: hostId,
            scopedAgentId: agentId,
            scopedCwd: activeCwd,
            allowRewind: false,
            allowInterrupt: allowInterrupt,
            allowFork: false,
            onQuoteReply: { _, text in handleScopedQuote(text) },
            onOpenFile: { path, line, endLine in handleScopedOpenFile(path: path, line: line, endLine: endLine) },
            onOpenDiff: { path in handleScopedOpenFile(path: path, line: nil, endLine: nil) },
            onOpenDirectImage: { reqHostId, reqCwd, path in
                imageGalleryPresentation = PromptImageGalleryPresentation(
                    items: [
                        OrbitPromptImageGalleryItem(
                            index: 0,
                            path: path,
                            label: OrbitFormatters.shortPath(path),
                            hostId: reqHostId,
                            cwd: reqCwd
                        )
                    ],
                    initialIndex: 0
                )
            },
            onNavigateAgent: { hId, aId in
                if let onNavigateAgent {
                    onNavigateAgent(hId, aId)
                } else {
                    store.selectAgent(hostId: hId, agentId: aId)
                }
            },
            onManualDisclosureToggle: { expanding in
                let window: TimeInterval = expanding ? 0.65 : 0.35
                suppressAutoFollowUntilUptime = max(
                    suppressAutoFollowUntilUptime,
                    ProcessInfo.processInfo.systemUptime + window
                )
                if expanding {
                    suppressAutoFollowIsExpansion = true
                }
            }
        )
    }

    private struct ScopedProjectionToken: Equatable {
        let key: String
        let turns: [FfiStageTurn]
        let isLatestTurnActive: Bool
        let agentStatusLabel: String?
        let hasLiveBackgroundTasks: Bool
        let stepDisplayMode: OrbitStepDisplayMode

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.key == rhs.key
        }
    }

    private var currentProjectionToken: ScopedProjectionToken {
        ScopedProjectionToken(
            key: projectionKey,
            turns: turns,
            isLatestTurnActive: isLatestTurnActive,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: store.stepDisplayMode
        )
    }

    @MainActor
    private func syncProjectionIfNeeded(using token: ScopedProjectionToken? = nil, force: Bool = false) {
        let resolved = token ?? currentProjectionToken
        if force || cachedProjectionKey != resolved.key {
            flattenedRows = resolved.turns.isEmpty
                ? []
                : OrbitStageRowBuilder.flatten(
                    turns: resolved.turns,
                    isLatestTurnActive: resolved.isLatestTurnActive,
                    agentStatusLabel: resolved.agentStatusLabel,
                    hasLiveBackgroundTasks: resolved.hasLiveBackgroundTasks,
                    stepDisplayMode: resolved.stepDisplayMode,
                    isPersonalAgentSession: false
                )
            cachedProjectionKey = resolved.key
        }
    }

    @MainActor
    private func syncPermissionsIfNeeded(force: Bool = false) {
        let nextKey = permissionsKey
        if force || cachedPermissionsKey != nextKey {
            cachedPendingPermissionIds = Set(nextKey)
            cachedPermissionsKey = nextKey
        }
    }

    @MainActor
    private func syncHostDisplayNamesIfNeeded(force: Bool = false) {
        let nextKey = hostsKey
        if force || cachedHostsKey != nextKey {
            cachedHostDisplayNames = computeHostDisplayNames()
            cachedHostsKey = nextKey
        }
    }

    @MainActor
    private func syncActionsIfNeeded(force: Bool = false) {
        let nextKey = actionsScopeKey
        if force || cachedActions == nil || cachedActionsScopeKey != nextKey {
            cachedActions = buildActions()
            cachedActionsScopeKey = nextKey
        }
    }

    @MainActor
    private func scheduleInitialScroll(proxy: ScrollViewProxy) {
        initialScrollTask?.cancel()
        initialScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
        }
    }

    @MainActor
    private func scheduleCoalescedScopedFollow(proxy: ScrollViewProxy) {
        let isSuppressed = OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
            nowUptime: ProcessInfo.processInfo.systemUptime,
            suppressUntilUptime: suppressAutoFollowUntilUptime
        )
        guard wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting, !isSuppressed else { return }
        coalescedFollowTask?.cancel()
        coalescedFollowTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 48_000_000)
            guard !Task.isCancelled else { return }
            let stillSuppressed = OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
                nowUptime: ProcessInfo.processInfo.systemUptime,
                suppressUntilUptime: suppressAutoFollowUntilUptime
            )
            guard wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting, !stillSuppressed else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
        }
    }

    private func handleScopedQuote(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let onQuoteIntoSteer {
            OrbitHaptics.trigger(.light)
            onQuoteIntoSteer(trimmed)
        } else {
            store.copyAssistantReply(trimmed)
        }
    }

    private func handleScopedOpenFile(
        path: String?,
        line: Int?,
        endLine: Int?,
        forceFileSheet: Bool = false
    ) {
        guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              !hostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let resolved = OrbitPathLogic.resolveWorkspaceFilePath(rawPath, rootCwd: activeCwd)
        if !forceFileSheet, line == nil, OrbitPathLogic.isDirectImagePreviewPath(resolved) {
            imageGalleryPresentation = PromptImageGalleryPresentation(
                items: [
                    OrbitPromptImageGalleryItem(
                        index: 0,
                        path: resolved,
                        label: OrbitFormatters.shortPath(resolved),
                        hostId: hostId,
                        cwd: activeCwd
                    )
                ],
                initialIndex: 0
            )
            return
        }
        filePreviewRequest = ScopedStageFilePreviewRequest(
            hostId: hostId,
            cwd: activeCwd,
            path: resolved,
            line: line,
            endLine: endLine
        )
    }

    var body: some View {
        let currentProjection = currentProjectionToken
        let currentPermissionsKey = permissionsKey
        let currentHostsKey = hostsKey
        let currentActionsKey = actionsScopeKey
        // Read strictly `@State flattenedRows` in `body` so each projection update flattens ONCE
        // inside `.onAppear` / `.onChange(of: currentProjection)` rather than twice per update.
        let rows = turns.isEmpty ? [] : flattenedRows
        let activeActions = cachedActions
        let disclosureHandler: OrbitManualDisclosureHandler = activeActions.map { owner in
            OrbitManualDisclosureHandler(owner: owner) { [weak owner] expanding in
                owner?.notifyManualDisclosureToggle(expanding: expanding)
            }
        } ?? .noop
        let pendingPermIds = cachedPendingPermissionIds
        let hostNames = cachedHostDisplayNames

        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                scopedScrollContent(
                    rows: rows,
                    activeActions: activeActions,
                    disclosureHandler: disclosureHandler,
                    pendingPermIds: pendingPermIds,
                    hostNames: hostNames
                )
                .onAppear {
                    syncActionsIfNeeded(force: true)
                    syncPermissionsIfNeeded(force: true)
                    syncHostDisplayNamesIfNeeded(force: true)
                    syncProjectionIfNeeded(force: true)
                    wasPinnedToBottom = true
                    isBottomAnchorVisible = true
                    scheduleInitialScroll(proxy: proxy)
                }
                .onDisappear {
                    initialScrollTask?.cancel()
                    initialScrollTask = nil
                    coalescedFollowTask?.cancel()
                    coalescedFollowTask = nil
                }
                .onChange(of: currentProjection) { _, nextProjection in
                    syncProjectionIfNeeded(using: nextProjection)
                }
                .onChange(of: currentPermissionsKey) { _, nextPermissions in
                    if cachedPermissionsKey != nextPermissions {
                        cachedPendingPermissionIds = Set(nextPermissions)
                        cachedPermissionsKey = nextPermissions
                    }
                }
                .onChange(of: currentHostsKey) {
                    syncHostDisplayNamesIfNeeded()
                }
                .onChange(of: currentActionsKey) {
                    syncActionsIfNeeded()
                }
                .onChange(of: scopeKey) {
                    expansionStore.reset()
                    cachedProjectionKey = ""
                    cachedActionsScopeKey = ""
                    syncActionsIfNeeded(force: true)
                    syncProjectionIfNeeded(force: true)
                    isScrollPhaseInteracting = false
                    suppressAutoFollowUntilUptime = 0
                    suppressAutoFollowIsExpansion = false
                    wasPinnedToBottom = true
                    isBottomAnchorVisible = true
                    coalescedFollowTask?.cancel()
                    coalescedFollowTask = nil
                    scheduleInitialScroll(proxy: proxy)
                }
                .onChange(of: contentRevisionToken) {
                    scheduleCoalescedScopedFollow(proxy: proxy)
                }
                .onChange(of: activityWave) {
                    scheduleCoalescedScopedFollow(proxy: proxy)
                }
                .overlay(alignment: .bottom) {
                    jumpToBottomOverlay(rows: rows, proxy: proxy)
                }
            }
            .id(scopeKey)
        }
        .sheet(item: $filePreviewRequest) { req in
            let storeRef = store
            ScopedStageFilePreviewSheet(
                request: req,
                readFile: { [weak storeRef] reqHostId, reqCwd, path in
                    guard let storeRef else {
                        return .failure(OrbitL10n.tr("Unable to load file"))
                    }
                    return await storeRef.readWorkspaceFileChunk(
                        hostId: reqHostId,
                        cwd: reqCwd,
                        path: path
                    )
                },
                highlightCode: { [weak storeRef] language, code in
                    guard let storeRef else { return nil }
                    return await storeRef.highlightWorkspaceCode(
                        language: language,
                        code: code,
                        maxLines: UInt32(OrbitVirtualCodeModel.highlightPageLines),
                        plainLineNumbers: []
                    )
                }
            )
            .environment(\.orbitPalette, palette)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $imageGalleryPresentation) { presentation in
            PromptImageGalleryView(
                presentation: presentation,
                reader: { reqHostId, reqCwd, path in
                    if let cachedActions {
                        return await cachedActions.readWorkspaceFile(hostId: reqHostId, cwd: reqCwd, path: path)
                    }
                    let outcome = await store.readWorkspaceFileChunk(hostId: reqHostId, cwd: reqCwd, path: path)
                    return outcome.value
                },
                onOpenFile: { path in
                    imageGalleryPresentation = nil
                    DispatchQueue.main.async {
                        handleScopedOpenFile(path: path, line: nil, endLine: nil, forceFileSheet: true)
                    }
                },
                onDismiss: {
                    imageGalleryPresentation = nil
                }
            )
            .environment(\.orbitPalette, palette)
        }
    }

    @ViewBuilder
    private func scopedScrollContent(
        rows: [StageDisplayRow],
        activeActions: StageTurnActions?,
        disclosureHandler: OrbitManualDisclosureHandler,
        pendingPermIds: Set<String>,
        hostNames: [String: String]
    ) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let actions = activeActions {
                    ForEach(rows, id: \.id) { row in
                        StageDisplayRowView(
                            row: row,
                            activeCwd: activeCwd,
                            selectedHostId: hostId,
                            isHostOnline: isHostOnline,
                            isActiveAgentTurnBusy: isLatestTurnActive,
                            expandAllWorkGroupsByDefault: store.expandAllWorkGroupsByDefault,
                            expandFirstStepByDefault: store.expandFirstStepByDefault,
                            expandFirstTurnByDefault: store.expandFirstTurnByDefault,
                            isPermissionLive: row.permissionContext.map { context in
                                let targetHost = context.childHostId ?? hostId
                                return pendingPermIds.contains(
                                    "\(targetHost)::\(context.childAgentId)::\(context.permissionRequestId)"
                                )
                            } ?? false,
                            hostName: row.isPersonalAgentReport && hostNames.count > 1
                                ? hostNames[row.reportSourceHostId ?? hostId]
                                : nil,
                            delegatedPromptContext: delegatedPromptContext,
                            livePendingPermissionIds: pendingPermIds,
                            actions: actions,
                            expansionStore: expansionStore,
                            onRequestRewind: { _, _ in },
                            onOpenImageGallery: { presentation in
                                imageGalleryPresentation = presentation
                            }
                        )
                        .equatable()
                        .id(row.id)
                    }
                }

                if let wave = activityWave {
                    StageActivityWaveView(
                        summary: wave,
                        isInteractive: onTapActivityWave != nil,
                        onTap: onTapActivityWave
                    )
                    .equatable()
                    .id("scoped_stage_activity_wave")
                    .transaction { $0.animation = nil }
                } else if isLatestTurnActive {
                    Color.clear
                        .frame(height: 36)
                        .id("scoped_stage_activity_wave_placeholder")
                        .accessibilityHidden(true)
                }

                Color.clear
                    .frame(height: max(12, bottomInset))
                    .id(bottomAnchorId)
                    .onAppear {
                        isBottomAnchorVisible = true
                        if !isUserDragging && !isScrollPhaseInteracting {
                            wasPinnedToBottom = true
                        }
                    }
                    .onDisappear {
                        isBottomAnchorVisible = false
                        let isSuppressed = OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
                            nowUptime: ProcessInfo.processInfo.systemUptime,
                            suppressUntilUptime: suppressAutoFollowUntilUptime
                        )
                        if !isSuppressed {
                            suppressAutoFollowIsExpansion = false
                        }
                        if isUserDragging
                            || isScrollPhaseInteracting
                            || OrbitStageDisclosureScrollLogic.shouldReleaseBottomPin(
                                isSuppressedForExpansion: isSuppressed && suppressAutoFollowIsExpansion,
                                isNearBottom: false
                            ) {
                            wasPinnedToBottom = false
                        }
                    }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.sm)
        }
        .environment(\.orbitManualDisclosureHandler, disclosureHandler)
        .modifier(ScopedScrollPhaseObserverModifier(isInteracting: $isScrollPhaseInteracting))
        .onChange(of: isScrollPhaseInteracting) { _, interacting in
            if !interacting && isBottomAnchorVisible {
                wasPinnedToBottom = true
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 6)
                .updating($isUserDragging) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    if value.translation.height > 12 {
                        wasPinnedToBottom = false
                        initialScrollTask?.cancel()
                        coalescedFollowTask?.cancel()
                    }
                }
                .onEnded { _ in
                    if isBottomAnchorVisible {
                        wasPinnedToBottom = true
                    }
                }
        )
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private func jumpToBottomOverlay(
        rows: [StageDisplayRow],
        proxy: ScrollViewProxy
    ) -> some View {
        let showJumpButton = !isBottomAnchorVisible && !rows.isEmpty
        ZStack {
            if showJumpButton {
                StageJumpToBottomButton(
                    isStreaming: isLatestTurnActive,
                    reduceMotion: reduceMotion
                ) {
                    OrbitHaptics.trigger(.light)
                    suppressAutoFollowUntilUptime = 0
                    suppressAutoFollowIsExpansion = false
                    wasPinnedToBottom = true
                    initialScrollTask?.cancel()
                    if let lastRowId = rows.last?.id {
                        proxy.scrollTo(lastRowId, anchor: .bottom)
                    }
                    OrbitMotion.withResolvedAnimation(OrbitMotion.overlay, reduceMotion: reduceMotion) {
                        proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                    }
                    initialScrollTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting else { return }
                        if let lastRowId = rows.last?.id {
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
                .accessibilityLabel(OrbitL10n.tr("Scroll to latest"))
            }
        }
        .padding(.bottom, OrbitSpacing.xs)
        .animation(
            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
            value: showJumpButton
        )
    }
}
