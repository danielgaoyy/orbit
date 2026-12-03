import SwiftUI

struct StreamStageView: View {
    @ObservedObject var store: OrbitIosStore
    @ObservedObject private var stageState: OrbitStageStreamState
    private let turnActions: StageTurnActions

    @Environment(\.orbitPalette) private var palette
    @State private var isBottomAnchorMounted: Bool = true
    @State private var wasPinnedToBottom: Bool = true
    @State private var isUserScrollInteracting: Bool = false
    @State private var lastScrollInteractionTime: CFTimeInterval = 0
    @State private var hasSufficientViewportHeight: Bool = true
    @State private var lastObservedTailTurnKey: String? = nil
    @State private var pendingPrependAnchorKey: String? = nil
    @State private var lastAutoScrollTime: CFTimeInterval = 0
    @State private var isProjectPickerPresented: Bool = false
    @State private var isWorkspacePickerPresented: Bool = false
    @State private var isHostPickerPresented: Bool = false
    @State private var isEnvironmentPickerPresented: Bool = false
    @State private var projectSearchQuery: String = ""
    @State private var activeFindMatchIdx: Int = 0
    @State private var pendingScrollTargetTurnKey: String? = nil

    init(store: OrbitIosStore) {
        self.store = store
        self._stageState = ObservedObject(wrappedValue: store.stageState)
        self.turnActions = StageTurnActions(store: store)
    }

    private let bottomAnchorId = "bottom_anchor"

    private var bottomScrollTargetId: String {
        turns.last?.key ?? bottomAnchorId
    }

    private var turns: [FfiStageTurn] {
        stageState.agentStage?.turns ?? []
    }

    private var isLatestTurnActive: Bool {
        // Single source of truth: trust authoritative foreground-running agent status
        // (matching Desktop `stream-stage.tsx`) so background-task waiting, pending permission
        // waits, or stale running tool items can never hold a turn in a spinning state.
        !turns.isEmpty && store.isActiveAgentRunning
    }

    private var hasLiveBackgroundTasks: Bool {
        !(stageState.agentStage?.insights.backgroundTasks.isEmpty ?? true)
    }

    private var pendingDecisionCount: Int {
        (stageState.agentStage?.pendingPermissions.count ?? 0)
            + (stageState.agentStage?.pendingQuestions.count ?? 0)
            + store.demoPendingPermissions.count
            + store.demoPendingQuestions.count
    }

    private var findMatchingTurnKeys: [String] {
        let q = store.stageFindQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        return turns.compactMap { turn in
            var haystack = ""
            if case let .userPrompt(_, _, text, _, _, _)? = turn.userPrompt {
                haystack.append(text)
            }
            if case let .assistantMessage(_, _, text, _, _, _)? = (turn.terminalReply ?? turn.lastAssistantReply) {
                haystack.append("\n" + text)
            }
            return haystack.lowercased().contains(q) ? turn.key : nil
        }
    }

    private var showScrollToBottomPill: Bool {
        !turns.isEmpty && !isBottomAnchorMounted && hasSufficientViewportHeight
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if !store.hosts.isEmpty {
                ConnectionStatusBannerView(store: store)
                if !store.isShowingGlobalOverview {
                    SubagentLineageStripView(store: store)
                    WorkspacePeerStripView(store: store)
                }
            }

            if store.isStageFindBarVisible {
                findInChatBar
            }

            Group {
                if store.isShowingGlobalOverview && !store.hosts.isEmpty {
                    GlobalOverviewView(store: store)
                } else if !store.isCoreReady && !store.hasDemoStageOverlay && !store.isDemoChatMode {
                    VStack {
                        Spacer()
                        OrbitSpinnerRingView(color: palette.primary, size: 22)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if store.hosts.isEmpty && !store.hasDemoStageOverlay && !store.isDemoChatMode {
                    unpairedZeroState
                } else if store.isDraftNewSession && turns.isEmpty {
                    newSessionZeroState
                } else if turns.isEmpty {
                    activeEmptyOrHydratingState
                } else {
                    turnStreamScrollView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !store.isShowingGlobalOverview && (!store.hosts.isEmpty || store.hasDemoStageOverlay || store.isDemoChatMode) {
                VStack(spacing: 0) {
                    SubagentApprovalBanner(store: store)
                    SubagentsTrackPill(store: store)
                    StickyDecisionDock(store: store)
                    SessionPlanShelfView(store: store)
                    OmniComposerView(store: store)
                }
            }
        }
        .onChange(of: store.jumpToTurnKey) { turnKey in
            guard let turnKey else { return }
            store.jumpToTurnKey = nil
            pendingScrollTargetTurnKey = turnKey
        }
    }

    private var findInChatBar: some View {
        let matches = findMatchingTurnKeys
        return HStack(spacing: OrbitSpacing.xs) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Find in conversation…"), text: $store.stageFindQuery)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !store.stageFindQuery.isEmpty {
                    Text(matches.isEmpty ? "0" : "\(min(activeFindMatchIdx + 1, matches.count))/\(matches.count)")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Button {
                guard !matches.isEmpty else { return }
                activeFindMatchIdx = (activeFindMatchIdx - 1 + matches.count) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.up")
                    .font(OrbitTypography.iconMicro)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)

            Button {
                guard !matches.isEmpty else { return }
                activeFindMatchIdx = (activeFindMatchIdx + 1) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.down")
                    .font(OrbitTypography.iconMicro)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)

            Button {
                store.isStageFindBarVisible = false
                store.stageFindQuery = ""
            } label: {
                Image(systemName: "xmark")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 6)
        .background(palette.elevated)
        .overlay(alignment: .bottom) { OrbitHairline() }
    }

    private var activeEmptyOrHydratingState: some View {
        VStack(spacing: OrbitSpacing.md) {
            Spacer(minLength: 24)
            if stageState.isStageHydrating {
                OrbitSpinnerRingView(color: palette.primary, size: 22)
                Text("Loading conversation…")
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgSecondary)
            } else if let err = stageState.activeStageLoadError, !err.isEmpty {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(palette.warning)
                Text(err)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, OrbitSpacing.xl)
                Button("Retry") {
                    if let hid = store.selectedHostId, let aid = store.selectedAgentId {
                        store.reloadAgentStage(hostId: hid, agentId: aid)
                    }
                }
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.primary)
            } else {
                Image(systemName: "text.bubble")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Text("Ready — send a message to continue")
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgSecondary)
            }
            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Turn Stream ScrollView

    private var loadOlderTurnsBar: some View {
        HStack {
            Spacer()
            Button {
                store.hapticLight()
                wasPinnedToBottom = false
                isBottomAnchorMounted = false
                pendingPrependAnchorKey = turns.first?.key
                store.loadOlderStageTurns()
            } label: {
                HStack(spacing: 6) {
                    if store.isLoadingOlderTurns {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.up.circle")
                            .font(OrbitTypography.iconSmall)
                    }
                    Text(store.isLoadingOlderTurns ? "Loading earlier turns…" : "Load earlier turns")
                        .font(OrbitTypography.meta(.medium))
                }
                .foregroundStyle(palette.fgSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.elevated)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
            .disabled(store.isLoadingOlderTurns)
            .accessibilityIdentifier("orbit.stage.loadOlder")
            Spacer()
        }
        .padding(.bottom, 4)
    }

    private var turnStreamScrollView: some View {
        let hostOnline = store.activeHost.map(isHostOnline(_:)) ?? true
        let firstTurnKey = turns.first?.key
        let lastTurnKey = turns.last?.key
        let firstStepBearingTurnKey = turns.first(where: { !$0.foldedSteps.isEmpty })?.key
        let livePendingPermissionIds = Set(
            store.globalPendingDecisions.filter { !$0.isQuestion }.map(\.requestId)
        )
        let hostDisplayNames: [String: String] = Dictionary(
            store.hosts.map { h in
                (h.hostId, h.displayName.isEmpty ? h.hostname : h.displayName)
            },
            uniquingKeysWith: { first, _ in first }
        )

        return GeometryReader { outerGeo in
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if stageState.stageHasOlderTurns {
                            loadOlderTurnsBar
                        }

                        ForEach(turns, id: \.key) { turn in
                            let isTurnActive = (turn.key == lastTurnKey) && isLatestTurnActive
                            StageTurnView(
                                turn: turn,
                                isTurnActive: isTurnActive,
                                agentStatusLabel: isTurnActive ? store.activeAgent?.statusLabel : nil,
                                hasLiveBackgroundTasks: isTurnActive && hasLiveBackgroundTasks,
                                isHostOnline: hostOnline,
                                activeCwd: store.activeCwd,
                                selectedHostId: store.selectedHostId,
                                isActiveAgentTurnBusy: store.isActiveAgentTurnBusy,
                                coalesceExploration: store.coalesceExploration,
                                expandAllWorkGroupsByDefault: store.expandAllWorkGroupsByDefault,
                                expandFirstStepByDefault: store.expandFirstStepByDefault,
                                expandFirstTurnByDefault: store.expandFirstTurnByDefault,
                                isFirstStepBearingTurn: turn.key == firstStepBearingTurnKey,
                                isFirstTurn: turn.key == firstTurnKey,
                                isPersonalAgentSession: store.isActiveAgentPersonalAgent,
                                livePendingPermissionIds: livePendingPermissionIds,
                                hostDisplayNames: hostDisplayNames,
                                actions: turnActions
                            )
                            .equatable()
                            .id(turn.key)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(bottomAnchorId)
                            .onAppear {
                                if #unavailable(iOS 18.0) {
                                    isBottomAnchorMounted = true
                                    if !isUserScrollInteracting {
                                        wasPinnedToBottom = true
                                    }
                                }
                            }
                            .onDisappear {
                                if #unavailable(iOS 18.0) {
                                    isBottomAnchorMounted = false
                                    if isUserScrollInteracting {
                                        wasPinnedToBottom = false
                                    }
                                }
                            }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.top, OrbitSpacing.md)
                    .padding(.bottom, OrbitSpacing.xl)
                }
                .id(store.selectedAgentId ?? "__draft__")
                .modifier(StageScrollObserverModifier(
                    isUserScrollInteracting: $isUserScrollInteracting,
                    lastScrollInteractionTime: $lastScrollInteractionTime,
                    isBottomAnchorMounted: $isBottomAnchorMounted,
                    wasPinnedToBottom: $wasPinnedToBottom
                ))
                .frame(width: outerGeo.size.width, height: outerGeo.size.height)
                .clipped()
                .accessibilityIdentifier("orbit.stage.scrollView")
                .orbitSoftScrollEdgeEffect()
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await store.pullToRefreshStage()
                }
                .onAppear {
                    hasSufficientViewportHeight = outerGeo.size.height >= 140
                    lastObservedTailTurnKey = turns.last?.key
                    if store.keepStageScrolledToTop {
                        wasPinnedToBottom = false
                        isBottomAnchorMounted = false
                        if let firstKey = turns.first?.key {
                            proxy.scrollTo(firstKey, anchor: .top)
                        }
                    } else {
                        wasPinnedToBottom = true
                        isBottomAnchorMounted = true
                        proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                        DispatchQueue.main.async {
                            guard !store.keepStageScrolledToTop else { return }
                            proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            guard pendingPrependAnchorKey == nil,
                                  wasPinnedToBottom,
                                  !isUserScrollInteracting,
                                  !store.keepStageScrolledToTop else { return }
                            proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: outerGeo.size.height) { newHeight in
                    let sufficient = newHeight >= 140
                    if hasSufficientViewportHeight != sufficient {
                        hasSufficientViewportHeight = sufficient
                    }
                }
                .onChange(of: pendingScrollTargetTurnKey) { targetKey in
                    guard let key = targetKey else { return }
                    pendingScrollTargetTurnKey = nil
                    wasPinnedToBottom = false
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(key, anchor: .center)
                    }
                }
                .onChange(of: turns.first?.key) { _ in
                    guard let anchorKey = pendingPrependAnchorKey else { return }
                    wasPinnedToBottom = false
                    isBottomAnchorMounted = false
                    DispatchQueue.main.async {
                        proxy.scrollTo(anchorKey, anchor: .top)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                            if pendingPrependAnchorKey == anchorKey {
                                if !isUserScrollInteracting {
                                    proxy.scrollTo(anchorKey, anchor: .top)
                                }
                                pendingPrependAnchorKey = nil
                            }
                        }
                    }
                }
                .onChange(of: store.selectedAgentId) { _ in
                    pendingPrependAnchorKey = nil
                    isUserScrollInteracting = false
                    lastObservedTailTurnKey = turns.last?.key
                    if store.keepStageScrolledToTop {
                        wasPinnedToBottom = false
                        isBottomAnchorMounted = false
                        DispatchQueue.main.async {
                            if let firstKey = turns.first?.key {
                                proxy.scrollTo(firstKey, anchor: .top)
                            }
                        }
                    } else {
                        wasPinnedToBottom = true
                        isBottomAnchorMounted = true
                        DispatchQueue.main.async {
                            proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            guard pendingPrependAnchorKey == nil,
                                  wasPinnedToBottom,
                                  !isUserScrollInteracting,
                                  !store.keepStageScrolledToTop else { return }
                            proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: stageState.agentStage?.latestSeq) { _ in
                    guard pendingPrependAnchorKey == nil,
                          !stageState.isLoadingOlderTurns,
                          wasPinnedToBottom,
                          !isUserScrollInteracting,
                          CFAbsoluteTimeGetCurrent() - lastScrollInteractionTime >= 0.35,
                          !store.keepStageScrolledToTop else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    guard now - lastAutoScrollTime >= 0.12 else { return }
                    lastAutoScrollTime = now
                    proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                }
                .onChange(of: turns.count) { _ in
                    let nextTailKey = turns.last?.key
                    let tailAppended = (nextTailKey != nil && nextTailKey != lastObservedTailTurnKey)
                    lastObservedTailTurnKey = nextTailKey
                    guard tailAppended,
                          !stageState.isLoadingOlderTurns,
                          pendingPrependAnchorKey == nil,
                          wasPinnedToBottom,
                          !isUserScrollInteracting,
                          CFAbsoluteTimeGetCurrent() - lastScrollInteractionTime >= 0.35,
                          !store.keepStageScrolledToTop else { return }
                    lastAutoScrollTime = CFAbsoluteTimeGetCurrent()
                    proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                    DispatchQueue.main.async {
                        guard pendingPrependAnchorKey == nil,
                              !stageState.isLoadingOlderTurns,
                              wasPinnedToBottom,
                              !isUserScrollInteracting,
                              !store.keepStageScrolledToTop else { return }
                        proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottom) {
                    if showScrollToBottomPill {
                        Button {
                            store.hapticLight()
                            store.keepStageScrolledToTop = false
                            isUserScrollInteracting = false
                            wasPinnedToBottom = true
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                isBottomAnchorMounted = true
                                proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                            }
                        } label: {
                            Group {
                                if store.isActiveAgentTurnBusy {
                                    HStack(spacing: 6) {
                                        PulsingDotView(color: palette.primary, size: 6)
                                        Image(systemName: "arrow.down")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(height: 36)
                                    .background(palette.elevated)
                                    .clipShape(Capsule())
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.75))
                                    .shadow(color: Color.black.opacity(palette.isDark ? 0.24 : 0.10), radius: 8, y: 2)
                                } else {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                        .frame(width: 36, height: 36)
                                        .background(palette.elevated)
                                        .clipShape(Circle())
                                        .overlay(Circle().strokeBorder(palette.hairline, lineWidth: 0.75))
                                        .shadow(color: Color.black.opacity(palette.isDark ? 0.24 : 0.10), radius: 8, y: 2)
                                }
                            }
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .accessibilityLabel(store.isActiveAgentRunning ? "Scroll to Streaming Output" : "Scroll to Latest Turn")
                    }
                }
                .clipped()
            }
        }
    }

    // MARK: - Unpaired Onboarding Zero-State

    private var unpairedZeroState: some View {
        VStack(spacing: OrbitSpacing.lg) {
            Spacer()

            VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "network")
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.primary)
                    .frame(width: 48, height: 48)
                    .background(palette.primary.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Text(OrbitL10n.tr("Pair Your First Host"))
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.fgPrimary)

                Text(OrbitL10n.tr("Run `orbit pair` on your Mac or Linux workstation to stream agents over LAN or E2EE Relay."))
                    .orbitSubheadStyle()
                    .foregroundStyle(palette.fgSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, OrbitSpacing.xl)
            }

            VStack(spacing: OrbitSpacing.sm) {
                if store.localDaemonUri != nil {
                    Button {
                        _ = store.connectLocalSimulatorHost()
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "bolt.horizontal.circle.fill")
                                .font(OrbitTypography.icon)
                            Text(OrbitL10n.tr("Connect Local Simulator Host"))
                                .font(OrbitTypography.subhead(.semibold))
                        }
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(minWidth: 240, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    store.hapticLight()
                    store.activeSheet = .qrPair
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(OrbitTypography.icon)
                        Text("Scan QR Code")
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(store.localDaemonUri == nil ? palette.onPrimary : palette.fgPrimary)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .frame(minWidth: 240, minHeight: OrbitSpacing.hitTarget)
                    .background(store.localDaemonUri == nil ? palette.primary : palette.elevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(store.localDaemonUri == nil ? Color.clear : palette.hairline, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)

                if store.pasteboardHasStrings {
                    Button {
                        if let uri = store.readPairingUriFromClipboard() {
                            _ = store.pairHost(uri: uri)
                        } else {
                            store.activeSheet = .qrPair
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            Image(systemName: "doc.on.clipboard")
                                .font(OrbitTypography.iconSmall)
                            Text("Paste Pairing URI")
                                .font(OrbitTypography.subhead(.medium))
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - New Session Minimalist Zen Canvas (Plan B)

    private var activeProjectLabel: String {
        if let matched = store.launchpadProjects.first(where: {
            OrbitFormatters.arePathsEquivalent($0.path, store.activeCwd)
        }) {
            return matched.name
        }
        return OrbitFormatters.shortPath(store.activeCwd)
    }

    private func isHostOnline(_ host: FfiHostCard) -> Bool {
        switch host.connectionState {
        case .onlineDirect, .onlineRelay:
            return true
        case .connectingDirect, .connectingRelay, .disconnected:
            return false
        }
    }

    private var activeLaunchpadProject: FfiLaunchpadProject? {
        store.launchpadProjects.first(where: {
            OrbitFormatters.arePathsEquivalent($0.path, store.activeCwd)
        })
    }

    private var activeGitInspection: FfiGitReposInspection? {
        store.gitReposInspection(for: store.activeCwd)
    }

    private var isActiveFolderGitRepo: Bool {
        if let insp = activeGitInspection { return insp.isGitRepo }
        if let proj = activeLaunchpadProject { return proj.isGitRepo }
        return store.activeGitBranch != nil
    }

    private var activeNestedGitRepos: [FfiNestedGitRepo] {
        if let insp = activeGitInspection, !insp.nestedGitRepos.isEmpty {
            return insp.nestedGitRepos
        }
        return activeLaunchpadProject?.nestedGitRepos ?? []
    }

    private var activeWorktreeLabel: String {
        guard store.draftUseWorktree else { return "Local" }
        if let nestedPath = store.draftWorktreeRepoPath, !nestedPath.isEmpty {
            return "Worktree · \(OrbitFormatters.shortPath(nestedPath))"
        }
        return "Worktree"
    }

    private var draftSelectedWorkspaceTitle: String {
        if let wsId = store.draftWorkspaceId,
           let ws = store.activeProjectCuratedWorkspaces.first(where: { $0.workspaceId == wsId }) {
            return ws.title
        }
        return "Unassigned"
    }

    private var newSessionZeroState: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    Spacer(minLength: OrbitSpacing.xl)

                    Text("What would you like to build?")
                        .font(.system(size: 23, weight: .medium, design: .default))
                        .tracking(-0.35)
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)

                    // Compact Contextual Readiness Pills: [Project ▾] [Workspace ▾] [Host ▾] [Local / Worktree ▾]
                    launchpadReadinessPillsRow
                        .padding(.top, 14)

                    // Quiet single-line Git branch or host connection caption
                    if let host = store.activeHost, !isHostOnline(host) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(palette.connectionColor(host.connectionState))
                                .frame(width: 6, height: 6)
                            Text("\(OrbitFormatters.compactTopBarConnectionLabel(for: host)) · \(host.displayName)")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        .padding(.top, 10)
                    } else if let branch = store.activeGitBranch, !branch.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text(store.draftUseWorktree ? "Worktree from \(branch)" : branch)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 10)
                    } else if !isActiveFolderGitRepo {
                        let nestedCount = activeNestedGitRepos.count
                        Text(nestedCount == 0
                            ? "Local folder (not a Git repo)"
                            : "Multi-repo folder · \(nestedCount) nested Git \(nestedCount == 1 ? "repo" : "repos")")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.top, 10)
                    }

                    Spacer(minLength: OrbitSpacing.xl)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.bottom, 24)
                .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
            .orbitSoftScrollEdgeEffect()
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await store.pullToRefreshStage()
            }
        }
    }

    private var launchpadReadinessPillsRow: some View {
        OrbitFlowLayout(spacing: OrbitSpacing.sm, rowSpacing: OrbitSpacing.xs + 2, alignment: .center) {
            Button {
                store.hapticLight()
                projectSearchQuery = ""
                isProjectPickerPresented.toggle()
            } label: {
                launchpadPillLabel {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Text(activeProjectLabel)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Project: \(activeProjectLabel)")
            .orbitCompactPopover(
                isPresented: $isProjectPickerPresented,
                arrowEdge: .top,
                palette: palette
            ) {
                projectPickerPopover
            }

            if store.isDraftNewSession && !store.activeProjectCuratedWorkspaces.isEmpty {
                Button {
                    store.hapticLight()
                    isWorkspacePickerPresented.toggle()
                } label: {
                    launchpadPillLabel {
                        Image(systemName: store.draftWorkspaceId != nil ? "square.stack.3d.up" : "tray")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(store.draftWorkspaceId != nil ? palette.accentViolet : palette.fgSecondary)
                        Text(draftSelectedWorkspaceTitle)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Workspace: \(draftSelectedWorkspaceTitle)")
                .orbitCompactPopover(
                    isPresented: $isWorkspacePickerPresented,
                    arrowEdge: .top,
                    palette: palette
                ) {
                    draftWorkspacePickerPopover
                }
            }

            if store.hosts.count > 1, let activeHost = store.activeHost {
                Button {
                    store.hapticLight()
                    isHostPickerPresented.toggle()
                } label: {
                    launchpadPillLabel {
                        Circle()
                            .fill(palette.connectionColor(activeHost.connectionState))
                            .frame(width: 6, height: 6)
                        Text(activeHost.displayName)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Host: \(activeHost.displayName)")
                .orbitCompactPopover(
                    isPresented: $isHostPickerPresented,
                    arrowEdge: .top,
                    palette: palette
                ) {
                    OrbitHostPickerPopover(
                        store: store,
                        showPairingActions: false,
                        onSelectHost: { hostId in
                            store.hapticLight()
                            store.selectHost(hostId)
                            isHostPickerPresented = false
                        }
                    )
                }
            }

            if store.isDraftNewSession {
                Button {
                    store.hapticLight()
                    store.requestGitReposInspection(for: store.activeCwd)
                    isEnvironmentPickerPresented.toggle()
                } label: {
                    launchpadPillLabel {
                        Image(systemName: store.draftUseWorktree ? "arrow.triangle.branch" : "laptopcomputer")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text(activeWorktreeLabel)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Execution environment: \(activeWorktreeLabel)")
                .orbitCompactPopover(
                    isPresented: $isEnvironmentPickerPresented,
                    arrowEdge: .top,
                    palette: palette
                ) {
                    environmentPickerPopover
                }
            }
        }
    }

    private var isPathProjectQuery: Bool {
        projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).contains("/")
    }

    private var filteredLaunchpadProjects: [FfiLaunchpadProject] {
        let q = projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.launchpadProjects }

        let tokens = q.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return store.launchpadProjects }

        let isPathMode = q.contains("/")

        func isSegmentBoundary(_ text: String, at index: String.Index) -> Bool {
            guard index > text.startIndex else { return true }
            guard index < text.endIndex else { return false }
            let prevIdx = text.index(before: index)
            let prev = text[prevIdx]
            if prev == "-" || prev == "_" || prev == "." || prev == "/" || prev == " " {
                return true
            }
            let curr = text[index]
            return prev.isLowercase && curr.isUppercase
        }

        func scoreToken(_ originalText: String, tokenLower: String) -> Int? {
            let lower = originalText.lowercased()
            if lower == tokenLower { return 0 }
            if lower.hasPrefix(tokenLower) { return 1 }

            var searchStart = lower.startIndex
            var firstMatch: String.Index?
            while searchStart < lower.endIndex,
                  let range = lower.range(of: tokenLower, range: searchStart..<lower.endIndex)
            {
                if firstMatch == nil { firstMatch = range.lowerBound }
                let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if let origIdx = originalText.index(
                    originalText.startIndex,
                    offsetBy: offset,
                    limitedBy: originalText.endIndex
                ), isSegmentBoundary(originalText, at: origIdx) {
                    return 2
                }
                searchStart = lower.index(after: range.lowerBound)
            }
            return firstMatch != nil ? 3 : nil
        }

        func compactHomePath(_ rawPath: String) -> String {
            let trimmed = rawPath.count > 1 ? rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) : rawPath
            let normalized = rawPath.hasPrefix("/") ? "/\(trimmed)" : trimmed
            let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count >= 3 && parts[0].isEmpty && (parts[1] == "Users" || parts[1] == "home") {
                let rest = parts.dropFirst(3).joined(separator: "/")
                return rest.isEmpty ? "~" : "~/\(rest)"
            }
            return normalized
        }

        func scoreProject(_ proj: FfiLaunchpadProject) -> Int? {
            if isPathMode {
                let tildePath = compactHomePath(proj.path)
                var worst = 0
                for token in tokens {
                    let r1 = scoreToken(tildePath, tokenLower: token)
                    let r2 = scoreToken(proj.path, tokenLower: token)
                    guard let best = (r1 != nil && r2 != nil) ? min(r1!, r2!) : (r1 ?? r2) else {
                        return nil
                    }
                    worst = max(worst, best)
                }
                return worst
            }

            if tokens.count == 1 {
                return scoreToken(proj.name, tokenLower: tokens[0])
            }

            var worst = 0
            for token in tokens {
                guard let rank = scoreToken(proj.name, tokenLower: token) else {
                    return nil
                }
                worst = max(worst, rank)
            }
            return worst + 1
        }

        return store.launchpadProjects.enumerated()
            .compactMap { idx, proj -> (idx: Int, rank: Int, proj: FfiLaunchpadProject)? in
                guard let rank = scoreProject(proj) else { return nil }
                return (idx, rank, proj)
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.idx < rhs.idx
            }
            .map(\.proj)
    }

    private func compactParentDir(for path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        guard let slashIdx = trimmed.lastIndex(of: "/"), slashIdx > trimmed.startIndex else {
            return trimmed
        }
        let parent = String(trimmed[..<slashIdx])
        let parts = parent.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count >= 3 && parts[0].isEmpty && (parts[1] == "Users" || parts[1] == "home") {
            let rest = parts.dropFirst(3).joined(separator: "/")
            return rest.isEmpty ? "~" : "~/\(rest)"
        }
        return parent
    }

    private var projectPickerPopover: some View {
        let count = max(1, filteredLaunchpadProjects.count)
        let listHeight = min(CGFloat(count) * 44 + 8, 220)
        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: "Projects")
                .padding(.horizontal, 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                TextField("Filter projects…", text: $projectSearchQuery)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)

            ScrollView(.vertical, showsIndicators: true) {
                projectRowsStack
            }
            .frame(height: listHeight)

            OrbitHairline()
                .padding(.horizontal, 20)
                .padding(.vertical, 2)

            OrbitPopoverActionRow(
                title: "Add new project…",
                systemImage: "folder.badge.plus"
            ) {
                isProjectPickerPresented = false
                store.openDirectoryBrowser()
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 10)
        .frame(width: 268)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var projectRowsStack: some View {
        VStack(alignment: .leading, spacing: 2) {
            if filteredLaunchpadProjects.isEmpty {
                Text(projectSearchQuery.isEmpty ? "No projects" : "No matching projects")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            } else {
                ForEach(filteredLaunchpadProjects) { proj in
                    let isSelected = OrbitFormatters.arePathsEquivalent(proj.path, store.activeCwd)
                    let subtitle = isPathProjectQuery ? compactParentDir(for: proj.path) : proj.branch
                    OrbitPopoverOptionRow(
                        title: proj.name,
                        subtitle: subtitle,
                        systemImage: "folder",
                        isSelected: isSelected
                    ) {
                        store.draftWorkspaceId = nil
                        store.selectWorkspaceDirectory(proj.path)
                        isProjectPickerPresented = false
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

    private var draftWorkspacePickerPopover: some View {
        VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: "Target Workspace")
                .padding(.horizontal, 10)

            VStack(alignment: .leading, spacing: 2) {
                OrbitPopoverOptionRow(
                    title: "Unassigned",
                    subtitle: "Start standalone in project inbox",
                    systemImage: "tray",
                    isSelected: store.draftWorkspaceId == nil
                ) {
                    store.draftWorkspaceId = nil
                    isWorkspacePickerPresented = false
                }

                ForEach(store.activeProjectCuratedWorkspaces, id: \.workspaceId) { ws in
                    OrbitPopoverOptionRow(
                        title: ws.title,
                        subtitle: ws.missionGoal,
                        systemImage: "square.stack.3d.up",
                        isSelected: store.draftWorkspaceId == ws.workspaceId
                    ) {
                        store.draftWorkspaceId = ws.workspaceId
                        isWorkspacePickerPresented = false
                    }
                }
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 10)
        .frame(width: 268)
    }

    private var environmentPickerPopover: some View {
        let canWorktreeRoot = isActiveFolderGitRepo
        let nestedRepos = activeNestedGitRepos

        let branch = store.activeGitBranch
        let localSubtitle = branch.map { "Edit directly on \($0)" } ?? "Work directly in project folder"
        let worktreeSubtitle = branch.map { "New branch from \($0)" } ?? "Isolated Git worktree for parallel tasks"

        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: "Execution")

            VStack(alignment: .leading, spacing: 2) {
                OrbitPopoverOptionRow(
                    title: "Local",
                    subtitle: localSubtitle,
                    systemImage: "laptopcomputer",
                    isSelected: !store.draftUseWorktree
                ) {
                    store.draftWorktreeRepoPath = nil
                    store.setDraftUseWorktree(false)
                    isEnvironmentPickerPresented = false
                }

                if canWorktreeRoot {
                    OrbitPopoverOptionRow(
                        title: "Worktree",
                        subtitle: worktreeSubtitle,
                        systemImage: "arrow.triangle.branch",
                        isSelected: store.draftUseWorktree && store.draftWorktreeRepoPath == nil
                    ) {
                        store.draftWorktreeRepoPath = nil
                        store.setDraftUseWorktree(true)
                        isEnvironmentPickerPresented = false
                    }
                } else if !nestedRepos.isEmpty {
                    OrbitHairline()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)

                    OrbitPopoverSectionHeader(title: "Worktree in Nested Repo")

                    ForEach(nestedRepos) { repo in
                        let isSelected = store.draftUseWorktree
                            && OrbitFormatters.arePathsEquivalent(store.draftWorktreeRepoPath ?? "", repo.path)
                        OrbitPopoverOptionRow(
                            title: repo.name,
                            subtitle: repo.gitBranch ?? repo.relativePath,
                            systemImage: "arrow.triangle.branch",
                            isSelected: isSelected
                        ) {
                            store.draftWorktreeRepoPath = repo.path
                            store.setDraftUseWorktree(true)
                            isEnvironmentPickerPresented = false
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted.opacity(0.6))
                            .frame(width: 16)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Worktree unavailable")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text("Selected folder is not a Git repository")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.fgMuted.opacity(0.8))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(width: 292)
    }

    private func launchpadPillLabel<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(palette.subtleFill)
        .clipShape(Capsule())
        .contentShape(Capsule())
    }
}

private struct StageScrollObserverModifier: ViewModifier {
    @Binding var isUserScrollInteracting: Bool
    @Binding var lastScrollInteractionTime: CFTimeInterval
    @Binding var isBottomAnchorMounted: Bool
    @Binding var wasPinnedToBottom: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollPhaseChange { _, newPhase in
                    let interacting = (newPhase == .interacting || newPhase == .decelerating)
                    isUserScrollInteracting = interacting
                    if interacting {
                        lastScrollInteractionTime = CFAbsoluteTimeGetCurrent()
                        if !isBottomAnchorMounted {
                            wasPinnedToBottom = false
                        }
                    } else {
                        wasPinnedToBottom = isBottomAnchorMounted
                    }
                }
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let distanceFromBottom = geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height)
                    return distanceFromBottom <= 64
                } action: { _, nearBottom in
                    if isBottomAnchorMounted != nearBottom {
                        isBottomAnchorMounted = nearBottom
                    }
                    if nearBottom && !isUserScrollInteracting {
                        wasPinnedToBottom = true
                    } else if !nearBottom && isUserScrollInteracting {
                        wasPinnedToBottom = false
                    }
                }
        } else {
            content
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { _ in
                            isUserScrollInteracting = true
                            lastScrollInteractionTime = CFAbsoluteTimeGetCurrent()
                        }
                        .onEnded { _ in
                            isUserScrollInteracting = false
                            lastScrollInteractionTime = CFAbsoluteTimeGetCurrent()
                        }
                )
        }
    }
}
