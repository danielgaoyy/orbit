import AppKit
import OrbitAppleDesign
import OrbitAppleLogic
import SwiftUI

// MARK: - Stage Overlays, Live Stall Banner, Compact Decision Footer & Turn Anchor Registry

struct OrbitMacStageTopPaginationOverlay: View {
    @Bindable var stageStore: OrbitStageStore
    @Bindable var controller: OrbitMacStageConversationController
    let isPaginatingJump: Bool
    let compactMode: Bool

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        if stageStore.isLoadingOlderTurns || isPaginatingJump {
            let trailingReserve = compactMode ? 0.0 : controller.overviewReserveWidth
            let label = isPaginatingJump
                ? OrbitL10n.tr("Jumping to earlier turn…")
                : OrbitL10n.tr("Loading earlier turns…")
            HStack(spacing: 6) {
                OrbitMacActivitySpinner(.inline)
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .orbitLiquidGlassSurface(cornerRadius: 14)
            .padding(.top, 10)
            .padding(.trailing, trailingReserve)
            .allowsHitTesting(false)
        }
    }
}

/// Pure layout metrics for the Stage top scroll veil so scrolled bubbles and prose dissolve
/// smoothly into `canvasColor` before reaching the unified floating Liquid Glass toolbar
/// (`titleBreadcrumb`, `toggleOverview`, `conversationActions`) while keeping resting Turn 0
/// crisp below `.padding(.top, 20)` and clearing the far-right overlay vertical scrollbar.
struct OrbitMacStageTopFadeMetrics: Equatable {
    static let scrollbarClearance: CGFloat = OrbitMacStageBottomFadeMetrics.scrollbarClearance
    static let defaultFadeHeight: CGFloat = 20
    static let compactFadeHeight: CGFloat = 14

    let solidBackingHeight: CGFloat
    let fadeHeight: CGFloat
    let trailingInset: CGFloat

    static func resolve(
        topSafeAreaInset: CGFloat,
        fadeHeight: CGFloat = defaultFadeHeight,
        overviewReserveWidth: CGFloat
    ) -> OrbitMacStageTopFadeMetrics {
        let clampedTop = topSafeAreaInset.isFinite ? max(0, topSafeAreaInset) : 0
        let clampedFade = fadeHeight.isFinite ? max(0, fadeHeight) : 0
        let clampedOverview = overviewReserveWidth.isFinite ? max(0, overviewReserveWidth) : 0
        return OrbitMacStageTopFadeMetrics(
            solidBackingHeight: clampedTop,
            fadeHeight: clampedFade,
            trailingInset: max(scrollbarClearance, clampedOverview)
        )
    }
}

/// Non-hit-testing top scroll veil mirroring `OrbitMacStageBottomFadeMaskOverlay`: paints solid
/// `canvasColor` across the unified toolbar safe area (`y = 0 .. safeAreaInsets.top`) so scrolled
/// user prompt bubbles and prose never collide with or bleed behind floating Liquid Glass toolbar
/// pills, followed by a soft downward feather matching the scroll-top resting margin while
/// sparing the right-edge vertical scrollbar and any docked Overview panel.
struct OrbitMacStageTopFadeMaskOverlay: View {
    @Bindable var controller: OrbitMacStageConversationController
    let canvasColor: Color
    var compactMode: Bool = false
    var fadeHeightOverride: CGFloat? = nil

    var body: some View {
        let metrics = OrbitMacStageTopFadeMetrics.resolve(
            topSafeAreaInset: controller.topSafeAreaInset,
            fadeHeight: fadeHeightOverride ?? (
                compactMode
                    ? OrbitMacStageTopFadeMetrics.compactFadeHeight
                    : OrbitMacStageTopFadeMetrics.defaultFadeHeight
            ),
            overviewReserveWidth: compactMode ? 0 : controller.overviewReserveWidth
        )
        VStack(alignment: .leading, spacing: 0) {
            if metrics.solidBackingHeight > 0 {
                canvasColor
                    .frame(height: metrics.solidBackingHeight)
            }
            if metrics.fadeHeight > 0 {
                LinearGradient(
                    stops: [
                        .init(color: canvasColor, location: 0.0),
                        .init(color: canvasColor.opacity(0.92), location: 0.18),
                        .init(color: canvasColor.opacity(0.55), location: 0.52),
                        .init(color: canvasColor.opacity(0.0), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: metrics.fadeHeight)
                .padding(.trailing, metrics.trailingInset)
            }
            Spacer(minLength: 0)
        }
        .ignoresSafeArea(edges: metrics.solidBackingHeight > 0 ? .top : [])
        .allowsHitTesting(false)
    }
}

/// Pure layout metrics for the Stage bottom scroll veil so the feather meets the topmost visible
/// Composer / Plan / Decision rim cleanly with zero gap while clearing the macOS vertical scrollbar
/// and any docked Overview panel on the trailing edge.
struct OrbitMacStageBottomFadeMetrics: Equatable {
    static let scrollbarClearance: CGFloat = 20
    static let defaultFadeHeight: CGFloat = 28
    static let topRimTuckOverlap: CGFloat = 2

    let fadeHeight: CGFloat
    let solidBackingHeight: CGFloat
    let trailingInset: CGFloat

    static func resolve(
        visibleDockHeight: CGFloat,
        overviewReserveWidth: CGFloat
    ) -> OrbitMacStageBottomFadeMetrics {
        let clampedDock = visibleDockHeight.isFinite ? max(0, visibleDockHeight) : 0
        let clampedOverview = overviewReserveWidth.isFinite ? max(0, overviewReserveWidth) : 0
        return OrbitMacStageBottomFadeMetrics(
            fadeHeight: defaultFadeHeight,
            solidBackingHeight: max(0, clampedDock - topRimTuckOverlap),
            trailingInset: max(scrollbarClearance, clampedOverview)
        )
    }
}

/// Non-hit-testing bottom scroll veil that seamlessly feathers scrolling turns into `canvasColor`
/// right at the topmost visible edge of the floating Composer / Plan / Decision dock, with a solid
/// `canvasColor` backing behind the dock area so scrolled text never snaps back in a gap, never
/// peeks through rounded Liquid Glass corners or the bottom margin, and clears the right scrollbar.
struct OrbitMacStageBottomFadeMaskOverlay: View {
    @Bindable var controller: OrbitMacStageConversationController
    let canvasColor: Color

    var body: some View {
        let metrics = OrbitMacStageBottomFadeMetrics.resolve(
            visibleDockHeight: controller.bottomDockInset,
            overviewReserveWidth: controller.overviewReserveWidth
        )
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            LinearGradient(
                stops: [
                    .init(color: canvasColor.opacity(0.0), location: 0.0),
                    .init(color: canvasColor.opacity(0.55), location: 0.48),
                    .init(color: canvasColor.opacity(0.92), location: 0.82),
                    .init(color: canvasColor, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: metrics.fadeHeight)

            if metrics.solidBackingHeight > 0 {
                canvasColor
                    .frame(height: metrics.solidBackingHeight)
            }
        }
        .padding(.trailing, metrics.trailingInset)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
    }
}

/// Dedicated empty state when the user rewound a conversation all the way back to turn zero.
struct OrbitMacStageRewoundEmptyOverlay: View {
    @Bindable var store: OrbitMacAppStore
    let scopeKey: String
    let cwd: String
    let gitBranch: String?
    let trailingReserve: CGFloat
    let palette: OrbitPalette

    var body: some View {
        if store.ui.rewoundToZeroScopes.contains(scopeKey) {
            let cleanBranch = gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasBranch = (cleanBranch?.isEmpty == false)
            ZStack {
                palette.canvas
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(OrbitL10n.tr("Conversation rewound to beginning — edit prompt below to continue"))
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                    if !cwd.isEmpty || hasBranch {
                        HStack(spacing: 6) {
                            if !cwd.isEmpty {
                                Text(OrbitPathLogic.shortPath(cwd))
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if !cwd.isEmpty && hasBranch {
                                Text("·")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            if let cleanBranch, !cleanBranch.isEmpty {
                                OrbitLucideIcon(.gitBranch, size: 11)
                                    .foregroundStyle(palette.fgMuted)
                                Text(cleanBranch)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    }
                    HStack(spacing: 14) {
                        HStack(spacing: 5) {
                            OrbitMacKbdBadge("↵", compact: true)
                            Text(OrbitL10n.tr("Send"))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                        HStack(spacing: 5) {
                            OrbitMacKbdBadge("⌘K", compact: true)
                            Text(OrbitL10n.tr("Commands"))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(24)
                .padding(.bottom, 64)
                .padding(.trailing, trailingReserve)
            }
            .environment(\.orbitPalette, palette)
            .allowsHitTesting(false)
        }
    }
}

/// 5-second slow-hydration retry banner when initial Stage load takes longer than expected.
struct OrbitMacStageSlowHydrationOverlay: View {
    @Bindable var store: OrbitMacAppStore
    let stageStore: OrbitStageStore?
    let scopeKey: String
    let hasKnownHistory: Bool
    let hasTurns: Bool
    let trailingReserve: CGFloat

    @Environment(\.orbitPalette) private var palette
    @State private var showRetryBanner: Bool = false
    @State private var isRetrying: Bool = false

    private var isHydrating: Bool {
        !store.isDraftNewSession
            && (stageStore?.isHydrating == true || (hasKnownHistory && !hasTurns))
    }

    var body: some View {
        Group {
            if showRetryBanner && isHydrating {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.warning)
                    Text(OrbitL10n.tr("Still loading conversation history…"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Button {
                        retryHydration()
                    } label: {
                        if isRetrying {
                            OrbitMacActivitySpinner(.inline)
                        } else {
                            Text(OrbitL10n.tr("Retry"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRetrying)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .orbitLiquidGlassSurface(cornerRadius: 14)
                .padding(.top, 14)
                .padding(.trailing, trailingReserve)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .task(id: "\(scopeKey)::\(isHydrating)") {
            showRetryBanner = false
            guard isHydrating else { return }
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isHydrating else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                showRetryBanner = true
            }
        }
    }

    private func retryHydration() {
        guard !isRetrying, let core = store.session?.core, let stageStore else { return }
        isRetrying = true
        Task { @MainActor in
            await stageStore.refreshDelta(core: core, forceFull: true)
            isRetrying = false
        }
    }
}

/// Crisp macOS 26 Liquid Glass stage-wide file drag-and-drop drop ring.
struct OrbitMacStageFileDropOverlay: View {
    @Bindable var store: OrbitMacAppStore
    let trailingReserve: CGFloat

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        if store.ui.isStageFileDropTargeted {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.accentColor.opacity(0.06))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        Color.accentColor.opacity(0.65),
                        style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                    )

                VStack(spacing: 8) {
                    Image(systemName: "paperclip.circle.fill")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                    Text(OrbitL10n.tr("Drop files to attach to prompt"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Files, images, PDFs & audio"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .orbitLiquidGlassSurface(cornerRadius: 18)
            }
            .padding(.top, 16)
            .padding(.leading, 16)
            .padding(.trailing, 16 + trailingReserve)
            .padding(.bottom, 16)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

/// Isolated Live Stall Detection Banner using deadline-based sleeping instead of a continuous
/// 1Hz `TimelineView` + 30Hz `turns.last` observation. Mounted inside unified `OrbitStageBottomDockView`
/// on Main Stage and inside `OrbitMacStageCompactDecisionFooter` on Subagent/Peer panes.
struct OrbitMacStageLiveStallBanner: View {
    @Bindable var store: OrbitMacAppStore
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey
    var bottomSpacing: CGFloat = 0

    @Environment(\.orbitPalette) private var palette
    @State private var activeStall: OrbitLiveStallState?
    @State private var isInterrupting: Bool = false

    private var isForegroundRunning: Bool {
        stageStore?.agentCard?.isForegroundRunning ?? false
    }

    private static func phaseLabel(for phase: FfiForegroundTurnPhase?) -> String {
        switch phase {
        case .thinking: return "thinking"
        case .working: return "working"
        case .responding: return "responding"
        case .compacting: return "compacting"
        case nil: return "running"
        }
    }

    var body: some View {
        let running = isForegroundRunning
        let isVisible = OrbitMacAppVisibilityState.shared.isVisible
        let offline = store.ui.isNetworkOffline
        let queuedCount = stageStore?.agentCard?.queuedPrompts.count ?? 0

        Group {
            if running, let stall = activeStall {
                stallBannerView(stall: stall)
                    .padding(.bottom, bottomSpacing)
            }
        }
        .task(id: "\(scope.storageKey)::\(running)::\(isVisible)::\(offline)::\(queuedCount)") {
            guard running && isVisible else {
                if activeStall != nil { activeStall = nil }
                return
            }
            while !Task.isCancelled {
                let card = stageStore?.agentCard
                guard card?.isForegroundRunning == true else {
                    activeStall = nil
                    return
                }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                let lastTurn = stageStore?.turns.last
                let startedAtMs = lastTurn?.startedAtMs ?? card?.foregroundStartedAtMs ?? nowMs
                let lastActivityMs = lastTurn?.latestActivityMs ?? card?.foregroundStartedAtMs
                let lastVisibleProgressMs = lastTurn?.latestVisibleProgressMs ?? lastTurn?.latestActivityMs
                let liveQueuedCount = card?.queuedPrompts.count ?? 0
                let stall = OrbitStageParityLogic.computeLiveStallState(
                    nowMs: nowMs,
                    startedAtMs: startedAtMs,
                    lastActivityMs: lastActivityMs,
                    lastVisibleProgressMs: lastVisibleProgressMs,
                    isNetworkOffline: store.ui.isNetworkOffline,
                    stallLabel: Self.phaseLabel(for: card?.foregroundPhase),
                    queuedNotificationCount: liveQueuedCount
                )

                let shouldShow = stall.isSilentStall || stall.isThinkingStall || stall.showInterruptContinue
                if shouldShow {
                    activeStall = stall
                    do {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    } catch {
                        return
                    }
                } else {
                    if activeStall != nil {
                        activeStall = nil
                    }
                    let lastAct = lastActivityMs ?? startedAtMs
                    let lastVis = lastVisibleProgressMs ?? startedAtMs
                    let untilSilentMs = max(1_000, 30_000 - max(0, nowMs - lastAct))
                    let untilThinkingMs = max(1_000, 90_000 - max(0, nowMs - lastVis))
                    let untilQueuedMs: Int64 = liveQueuedCount > 0
                        ? max(1_000, 15_000 - max(0, nowMs - lastAct))
                        : Int64.max
                    let sleepMs = min(10_000, min(untilSilentMs, min(untilThinkingMs, untilQueuedMs)))
                    do {
                        try await Task.sleep(nanoseconds: UInt64(max(1_000, sleepMs)) * 1_000_000)
                    } catch {
                        return
                    }
                }
            }
        }
    }

    private func stallBannerView(stall: OrbitLiveStallState) -> some View {
        let headline: String = {
            if stall.isThinkingStall {
                return OrbitL10n.tr("Extended thinking — no visible output yet")
            }
            if stall.showInterruptContinue && !stall.isSilentStall {
                return OrbitL10n.tr("Queued message waiting for turn progress")
            }
            return OrbitL10n.tr("Response is taking longer than usual")
        }()
        let elapsedText = OrbitMacStageLogic.formatCompactDuration(ms: stall.elapsedMs)

        return HStack(spacing: 10) {
            Image(systemName: "hourglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.warning)

            VStack(alignment: .leading, spacing: 1) {
                Text(headline)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text(OrbitL10n.fmt("Running for %@", elapsedText))
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)
            }

            Spacer(minLength: 8)

            Button {
                triggerInterruptAndContinue()
            } label: {
                if isInterrupting {
                    OrbitMacActivitySpinner(.inline)
                } else {
                    Text(OrbitL10n.tr("Interrupt & Continue"))
                        .font(.system(size: 12, weight: .semibold))
                }
            }
            .buttonStyle(OrbitMacProminentCapsuleButtonStyle(tint: palette.warning))
            .disabled(isInterrupting)

            Button(OrbitL10n.tr("Stop")) {
                stopScopedAgent()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isInterrupting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .orbitLiquidGlassSurface(cornerRadius: 14)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.warning.opacity(0.45), lineWidth: 0.75)
        )
    }

    private func triggerInterruptAndContinue() {
        guard !isInterrupting else { return }
        isInterrupting = true
        Task { @MainActor in
            await store.interruptAgentAndContinue(
                hostId: scope.hostId,
                agentId: scope.agentId,
                followUpPrompt: nil
            )
            isInterrupting = false
        }
    }

    private func stopScopedAgent() {
        if store.activeScope == scope {
            store.stopActiveAgent()
            return
        }
        guard let core = store.session?.core else { return }
        let hostId = scope.hostId
        let agentId = scope.agentId
        Task { @MainActor in
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: hostId, agentId: agentId)
            }
        }
    }
}

/// Standalone inline floating dock used ONLY when `OrbitMacStageConversationView` is hosted outside
/// `OrbitStageContainerViewController` (`mountsInlineDecisionsDeck == true`).
struct OrbitMacStageFloatingDockOverlay: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var controller: OrbitMacStageConversationController
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey
    let maxColumnWidth: CGFloat
    let horizontalInset: CGFloat
    let trailingReserve: CGFloat
    let includePendingDecisions: Bool

    var body: some View {
        OrbitLiquidGlassGroup(spacing: 8) {
            VStack(spacing: 0) {
                OrbitMacStageLiveStallBanner(
                    store: store,
                    stageStore: stageStore,
                    scope: scope,
                    bottomSpacing: 8
                )

                OrbitMacStageFailoverDock(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    bottomSpacing: 8
                )

                if includePendingDecisions, let stageStore {
                    OrbitMacStagePendingDecisionsDeck(
                        store: store,
                        preferences: preferences,
                        stageStore: stageStore,
                        hostId: scope.hostId,
                        agentId: scope.agentId
                    )
                }
            }
        }
        .frame(maxWidth: maxColumnWidth)
        .padding(.leading, horizontalInset)
        .padding(.trailing, horizontalInset + trailingReserve)
        .padding(.bottom, max(96, controller.bottomDockInset + 10))
    }
}

/// Subagent / Peer compact viewport footer mounting Live Stall + Failover + Pending Decisions (scoped to Inspector focus).
struct OrbitMacStageCompactDecisionFooter: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey
    var horizontalPadding: CGFloat = 12

    var body: some View {
        OrbitLiquidGlassGroup(spacing: 8) {
            VStack(spacing: 0) {
                OrbitMacStageLiveStallBanner(
                    store: store,
                    stageStore: stageStore,
                    scope: scope,
                    bottomSpacing: 6
                )

                OrbitMacStageFailoverDock(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    bottomSpacing: 6
                )

                if let stageStore {
                    OrbitMacStagePendingDecisionsDeck(
                        store: store,
                        preferences: preferences,
                        stageStore: stageStore,
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        isInspectorSurface: true
                    )
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
    }
}

struct OrbitMacStageJumpToLatestOverlay: View {
    @Bindable var controller: OrbitMacStageConversationController
    let stageStore: OrbitStageStore?
    var compactMode: Bool = false
    var hasFloatingBottomDock: Bool = false
    var hasTurnsOverride: Bool? = nil
    var isRunningOverride: Bool? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hasTurns = hasTurnsOverride ?? (stageStore?.hasTurns == true)
        let showButton = !controller.isNearBottom && hasTurns
        let isRunning = showButton && (isRunningOverride ?? (stageStore?.agentCard?.isForegroundRunning ?? false))
        let shouldPulse = isRunning && !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
        let bottomInset = OrbitMacConversationDockMetrics.jumpToLatestBottomInset(
            compactMode: compactMode,
            hasFloatingBottomDock: hasFloatingBottomDock,
            bottomDockInset: controller.bottomDockInset
        )
        let trailingInset: CGFloat = compactMode ? 0 : controller.overviewReserveWidth

        // Keep the single 30×30pt Liquid Glass button mounted whenever the session has turns so
        // crossing `isNearBottom` never allocates a fresh `NSGlassEffectView` / `CABackdropLayer`
        // shader pipeline mid-flick during 120Hz scrolling.
        VStack {
            Spacer()
            if hasTurns {
                Button {
                    controller.requestScrollToBottom()
                } label: {
                    jumpToLatestCircleSurface {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .symbolEffect(
                                .pulse.byLayer,
                                options: .repeating.speed(0.75),
                                isActive: shouldPulse
                            )
                    }
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .allowsHitTesting(showButton)
                .accessibilityHidden(!showButton)
                .accessibilityValue(isRunning ? OrbitL10n.tr("Running") : "")
                .help(OrbitL10n.tr("Jump to latest"))
                .padding(.bottom, bottomInset)
                .padding(.trailing, trailingInset)
                .opacity(showButton ? 1 : 0)
                .scaleEffect(showButton ? 1 : 0.92)
                .animation(.easeOut(duration: 0.16), value: showButton)
            }
        }
    }

    @ViewBuilder
    private func jumpToLatestCircleSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: 30, height: 30)
            .orbitLiquidGlassCircle(interactive: true)
    }
}

struct OrbitMacRewindSheetPresenter: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var rewindState: OrbitStageRewindSheetState

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .sheet(isPresented: Binding(
                get: { rewindState.request != nil },
                set: {
                    if !$0 {
                        rewindState.request = nil
                    }
                }
            )) {
                if let req = rewindState.request {
                    OrbitMacStageRewindSheet(
                        store: store,
                        hostId: req.hostId,
                        agentId: req.agentId,
                        toBeforeSeq: req.seq,
                        promptText: req.promptText,
                        onDismiss: {
                            rewindState.request = nil
                        }
                    )
                }
            }
    }
}

// MARK: - Persistent Per-Scope Turn Height Cache (Survives Conversation Switches for Instant Windowing)

@MainActor
final class OrbitStageTurnHeightCache {
    static let shared = OrbitStageTurnHeightCache(maxEntries: 1_024)

    private struct Key: Hashable {
        let scopeKey: String
        let turnKey: String
        let turnVersion: UInt64
        let widthBucket: Int
        let fontBucket: Int
    }

    private let maxEntries: Int
    private var heights: [Key: CGFloat] = [:]
    private var lastAccessTick: [Key: UInt64] = [:]
    private var accessClock: UInt64 = 0

    private static let purgeHookRegistration: Void = {
        OrbitDesignCacheManager.registerPurgeHook("OrbitStageTurnHeightCache") {
            Task { @MainActor in
                OrbitStageTurnHeightCache.shared.clear()
            }
        }
    }()

    init(maxEntries: Int = 1_024) {
        self.maxEntries = max(64, maxEntries)
    }

    static func widthBucket(for columnWidth: CGFloat) -> Int {
        let safe = columnWidth.isFinite ? max(320, columnWidth) : 680
        return Int((safe / 16.0).rounded())
    }

    static func fontBucket(for density: OrbitPlatformDensity) -> Int {
        Int((density.scaledReadingFontSize * 10).rounded()) * 1_000
            + Int((density.scaledCodeFontSize * 10).rounded())
    }

    /// Side-effect-free O(1) lookup safe inside SwiftUI `body`.
    func peek(
        scopeKey: String,
        turnKey: String,
        turnVersion: UInt64,
        widthBucket: Int,
        fontBucket: Int
    ) -> CGFloat? {
        guard !scopeKey.isEmpty, !turnKey.isEmpty else { return nil }
        let key = Key(
            scopeKey: scopeKey,
            turnKey: turnKey,
            turnVersion: turnVersion,
            widthBucket: widthBucket,
            fontBucket: fontBucket
        )
        return heights[key]
    }

    /// Records an exact measured height from a real mounted `OrbitMacStageTurnCardView` (never placeholders).
    func record(
        height: CGFloat,
        scopeKey: String,
        turnKey: String,
        turnVersion: UInt64,
        widthBucket: Int,
        fontBucket: Int
    ) {
        _ = Self.purgeHookRegistration
        guard height.isFinite, height > 1.0, !scopeKey.isEmpty, !turnKey.isEmpty else { return }
        let key = Key(
            scopeKey: scopeKey,
            turnKey: turnKey,
            turnVersion: turnVersion,
            widthBucket: widthBucket,
            fontBucket: fontBucket
        )
        if let existing = heights[key], abs(existing - height) <= 0.5 {
            accessClock &+= 1
            lastAccessTick[key] = accessClock
            return
        }
        accessClock &+= 1
        heights[key] = height
        lastAccessTick[key] = accessClock
        if heights.count > maxEntries {
            evictOldest()
        }
    }

    func clear() {
        heights.removeAll(keepingCapacity: false)
        lastAccessTick.removeAll(keepingCapacity: false)
        accessClock = 0
    }

    private func evictOldest() {
        let targetCount = max(32, (maxEntries * 3) / 4)
        let overflow = heights.count - targetCount
        guard overflow > 0 else { return }
        let victims = lastAccessTick.sorted { $0.value < $1.value }.prefix(overflow)
        for (k, _) in victims {
            heights.removeValue(forKey: k)
            lastAccessTick.removeValue(forKey: k)
        }
    }
}

// MARK: - Zero-Render Turn Frame Registry (Outline Jump Rail & Exact Turn Scrolling)

@MainActor
final class OrbitMacStageTurnAnchorRegistry {
    private(set) var framesByKey: [String: CGRect] = [:]
    private(set) var fenwickTree = OrbitFenwickLayoutTree()
    private(set) var fenwickTurnKeys: [String] = []
    private var fenwickIndexByKey: [String: Int] = [:]
    private(set) var fenwickTopOffset: CGFloat = 20
    var onFrameUpdated: ((String, CGRect) -> Void)?

    /// Synchronizes estimated/cached turn heights & top gaps into an `O(log N)` Fenwick tree
    /// whenever the ordered turn roster changes so `OrbitStageViewportWindowPlanner` performs
    /// `O(log N)` binary lifting even across 2,000+ unmounted offscreen turns.
    func syncFenwickBaseline(
        turnKeys: [String],
        heights: [CGFloat],
        topGaps: [CGFloat],
        leadingTopOffset: CGFloat
    ) {
        guard turnKeys.count == heights.count, turnKeys.count == topGaps.count else { return }
        fenwickTopOffset = max(0, leadingTopOffset)
        if turnKeys == fenwickTurnKeys && fenwickTree.count == turnKeys.count {
            return
        }
        fenwickTurnKeys = turnKeys
        var indexMap: [String: Int] = Dictionary(minimumCapacity: turnKeys.count)
        var resolvedHeights: [Double] = []
        var trailingGaps: [Double] = []
        resolvedHeights.reserveCapacity(turnKeys.count)
        trailingGaps.reserveCapacity(turnKeys.count)
        for i in 0..<turnKeys.count {
            let key = turnKeys[i]
            indexMap[key] = i
            let h = framesByKey[key]?.height ?? heights[i]
            resolvedHeights.append(Double(max(1, h)))
            let nextGap = (i + 1 < topGaps.count) ? topGaps[i + 1] : 0
            trailingGaps.append(Double(max(0, nextGap)))
        }
        if let firstGap = topGaps.first, firstGap > 0 {
            fenwickTopOffset += firstGap
        }
        fenwickIndexByKey = indexMap
        fenwickTree.rebuild(heights: resolvedHeights, gaps: trailingGaps)
    }

    func update(turnKey: String, frame: CGRect) {
        guard frame.height > 0 else { return }
        if let existing = framesByKey[turnKey],
           abs(existing.minY - frame.minY) <= 0.25,
           abs(existing.height - frame.height) <= 0.25 {
            return
        }
        framesByKey[turnKey] = frame
        if let idx = fenwickIndexByKey[turnKey], idx < fenwickTree.count {
            _ = fenwickTree.updateSlot(at: idx, height: Double(frame.height))
        }
        onFrameUpdated?(turnKey, frame)
    }

    func frame(for turnKey: String) -> CGRect? {
        framesByKey[turnKey]
    }

    func removeAll() {
        framesByKey.removeAll(keepingCapacity: true)
        fenwickTurnKeys.removeAll(keepingCapacity: true)
        fenwickIndexByKey.removeAll(keepingCapacity: true)
        fenwickTree.rebuild(heights: [], gaps: [])
    }

    func prune(keeping validKeys: Set<String>) {
        guard framesByKey.count > validKeys.count + 8 else { return }
        framesByKey = framesByKey.filter { validKeys.contains($0.key) }
    }
}

struct OrbitMacTurnFrameReporter: View {
    static let coordinateSpaceName = "orbitStageScrollContent"
    let turnKey: String
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
    var heightCacheContext: (scopeKey: String, turnVersion: UInt64, widthBucket: Int, fontBucket: Int)? = nil

    var body: some View {
        GeometryReader { proxy in
            let rect = proxy.frame(in: .named(Self.coordinateSpaceName))
            Color.clear
                .onAppear {
                    report(rect)
                }
                .onChange(of: rect) { _, nextRect in
                    report(nextRect)
                }
        }
    }

    private func report(_ rect: CGRect) {
        anchorRegistry.update(turnKey: turnKey, frame: rect)
        // Skip polluting persistent height cache with transient frames while user is live-resizing
        // the window, dragging a split divider, or animating a split-pane transition.
        let isLiveResize = OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: NSApp.keyWindow)
        if !isLiveResize, let ctx = heightCacheContext, rect.height > 1.0 {
            OrbitStageTurnHeightCache.shared.record(
                height: rect.height,
                scopeKey: ctx.scopeKey,
                turnKey: turnKey,
                turnVersion: ctx.turnVersion,
                widthBucket: ctx.widthBucket,
                fontBucket: ctx.fontBucket
            )
        }
    }
}
