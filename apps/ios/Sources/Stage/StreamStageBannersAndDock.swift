import Combine
import SwiftUI

// MARK: - Isolated Floating Composer & Decision Dock (Coarse Token Subscription Only)

@MainActor
private final class StreamStageFloatingDockObserver: ObservableObject {
    struct Snapshot: Equatable {
        let decisionDockVersion: UInt64
        let planShelfVersion: UInt64
        let isAutocompleteActive: Bool
    }

    let snapshotPublisher: AnyPublisher<Snapshot, Never>

    init(store: OrbitIosStore) {
        self.snapshotPublisher = store.stageState.$decisionDockVersion
            .combineLatest(
                store.stageState.$planShelfVersion,
                store.composerState.$isAutocompleteActive
            )
            .map { decisionVersion, planVersion, autocomplete in
                Snapshot(
                    decisionDockVersion: decisionVersion,
                    planShelfVersion: planVersion,
                    isAutocompleteActive: autocomplete
                )
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

/// Hosts `StickyDecisionDock`, `SessionPlanShelfView`, and `OmniComposerView` behind coarse
/// sub-projection version tokens (`decisionDockVersion`, `planShelfVersion`, `isAutocompleteActive`)
/// so 30Hz prose token deltas never re-evaluate the composer or decision dock.
struct StreamStageFloatingDockView: View {
    let store: OrbitIosStore
    let sessionKey: StageSessionKey
    let stageHeight: CGFloat
    let effectiveTopInset: CGFloat
    let isShowingTurnStream: Bool
    let showFloatingComposerDock: Bool
    let isLowerHalfDocked: Bool
    let tabletopHingeHeight: CGFloat
    let tabletopLowerDeckHeight: CGFloat
    let tabletopLiftClearance: CGFloat
    let featherVeilBaseColor: Color
    @Binding var bottomDockHeight: CGFloat
    @Binding var composerHeight: CGFloat
    @Binding var isPlanEditorPresented: Bool

    @StateObject private var observer: StreamStageFloatingDockObserver
    @State private var observedSnapshot: StreamStageFloatingDockObserver.Snapshot

    init(
        store: OrbitIosStore,
        sessionKey: StageSessionKey,
        stageHeight: CGFloat,
        effectiveTopInset: CGFloat,
        isShowingTurnStream: Bool,
        showFloatingComposerDock: Bool,
        isLowerHalfDocked: Bool,
        tabletopHingeHeight: CGFloat,
        tabletopLowerDeckHeight: CGFloat,
        tabletopLiftClearance: CGFloat,
        featherVeilBaseColor: Color,
        bottomDockHeight: Binding<CGFloat>,
        composerHeight: Binding<CGFloat>,
        isPlanEditorPresented: Binding<Bool>
    ) {
        self.store = store
        self.sessionKey = sessionKey
        self.stageHeight = stageHeight
        self.effectiveTopInset = effectiveTopInset
        self.isShowingTurnStream = isShowingTurnStream
        self.showFloatingComposerDock = showFloatingComposerDock
        self.isLowerHalfDocked = isLowerHalfDocked
        self.tabletopHingeHeight = tabletopHingeHeight
        self.tabletopLowerDeckHeight = tabletopLowerDeckHeight
        self.tabletopLiftClearance = tabletopLiftClearance
        self.featherVeilBaseColor = featherVeilBaseColor
        self._bottomDockHeight = bottomDockHeight
        self._composerHeight = composerHeight
        self._isPlanEditorPresented = isPlanEditorPresented
        self._observer = StateObject(wrappedValue: StreamStageFloatingDockObserver(store: store))
        self._observedSnapshot = State(initialValue: StreamStageFloatingDockObserver.Snapshot(
            decisionDockVersion: store.stageState.decisionDockVersion,
            planShelfVersion: store.stageState.planShelfVersion,
            isAutocompleteActive: store.composerState.isAutocompleteActive
        ))
    }

    var body: some View {
        let _ = observedSnapshot.decisionDockVersion
        let _ = observedSnapshot.planShelfVersion
        let availableStageHeight = isLowerHalfDocked
            ? max(120, tabletopLowerDeckHeight - tabletopHingeHeight)
            : max(0, stageHeight - effectiveTopInset - tabletopLiftClearance)
        let budgets = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: availableStageHeight,
            composerHeight: composerHeight,
            veilHeight: isLowerHalfDocked ? 0 : 36,
            hasDecisions: StickyDecisionDock.hasContent(store: store),
            hasPlanShelf: SessionPlanShelfView.hasContent(store: store),
            isAutocompleteActive: observedSnapshot.isAutocompleteActive
        )

        VStack(spacing: 0) {
            if isLowerHalfDocked {
                // Clear the physical horizontal crease on half-folded iPhone Duo.
                ZStack {
                    featherVeilBaseColor
                    OrbitHairline()
                }
                .frame(height: max(1, tabletopHingeHeight))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            } else if !isShowingTurnStream {
                // For active turn streams, `StageTurnStreamView` paints the 36pt feather veil
                // directly beneath its Jump-to-Bottom FAB so scrolled rows dissolve smoothly
                // while the glass FAB remains crisp above the veil.
                LinearGradient(
                    colors: [featherVeilBaseColor.opacity(0.0), featherVeilBaseColor],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 36)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }

            VStack(spacing: 0) {
                StickyDecisionDock(
                    store: store,
                    availableHeight: budgets.decisionBudget,
                    isPlanEditorPresented: $isPlanEditorPresented
                )
                .id(sessionKey)
                SessionPlanShelfView(
                    store: store,
                    viewportCap: budgets.planShelfBudget
                )
                .id(sessionKey)
                if isLowerHalfDocked {
                    Spacer(minLength: 0)
                }
                OmniComposerView(
                    store: store,
                    autocompleteHeightLimit: budgets.autocompleteBudget >= OrbitSpacing.hitTarget ? budgets.autocompleteBudget : 0
                )
                .onPreferenceChange(StageComposerHeightKey.self) { height in
                    let nextHeight = showFloatingComposerDock ? height : 0
                    if abs(composerHeight - nextHeight) > 0.5 {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { composerHeight = nextHeight }
                    }
                }
            }
            .frame(
                maxHeight: isLowerHalfDocked ? max(0, tabletopLowerDeckHeight - tabletopHingeHeight) : nil,
                alignment: .bottom
            )
            .background(
                GeometryReader { dockGeo in
                    Color.clear
                        .onAppear {
                            let nextHeight = showFloatingComposerDock ? dockGeo.size.height : 0
                            if abs(bottomDockHeight - nextHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { bottomDockHeight = nextHeight }
                            }
                        }
                        .onChange(of: dockGeo.size.height) { _, newHeight in
                            let nextHeight = showFloatingComposerDock ? newHeight : 0
                            if abs(bottomDockHeight - nextHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { bottomDockHeight = nextHeight }
                            }
                        }
                }
            )
            .background(featherVeilBaseColor.ignoresSafeArea(edges: .bottom))
        }
        .padding(.bottom, tabletopLiftClearance)
        .onReceive(observer.snapshotPublisher) { next in
            if observedSnapshot != next {
                observedSnapshot = next
            }
        }
    }
}

// MARK: - Top Pinned Chrome Overlay (Peer Strip, Away Banner & Find-In-Chat)

struct StreamStageTopChromeOverlay: View {
    @ObservedObject var store: OrbitIosStore
    let stageState: OrbitStageStreamState
    let sessionKey: StageSessionKey
    let isShowingTurnStream: Bool
    let hasTopPinnedChromeContainer: Bool
    let topHeaderInset: CGFloat
    @Binding var topChromeHeight: CGFloat
    @Binding var pendingScrollTargetTurnKey: String?

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            if !store.hosts.isEmpty && !store.isShowingGlobalOverview && !store.isShowingPersonalAgentSetup {
                if store.isActiveAgentPersonalAgent {
                    PersonalAgentAwayBannerView(store: store)
                } else {
                    WorkspacePeerStripView(store: store)
                }
            }

            if store.isStageFindBarVisible && isShowingTurnStream {
                StreamStageFindBarView(
                    store: store,
                    stageState: stageState,
                    sessionKey: sessionKey,
                    pendingScrollTargetTurnKey: $pendingScrollTargetTurnKey
                )
            }
        }
        .background(palette.canvas)
        .background(
            GeometryReader { chromeGeo in
                Color.clear
                    .onAppear {
                        let clamped = hasTopPinnedChromeContainer ? max(0, chromeGeo.size.height) : 0
                        if abs(topChromeHeight - clamped) > 0.5 {
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) { topChromeHeight = clamped }
                        }
                    }
                    .onChange(of: chromeGeo.size.height) { _, newHeight in
                        let clamped = hasTopPinnedChromeContainer ? max(0, newHeight) : 0
                        if abs(topChromeHeight - clamped) > 0.5 {
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) { topChromeHeight = clamped }
                        }
                    }
            }
        )
        .overlay(alignment: .bottom) {
            if topChromeHeight > 0.5 {
                LinearGradient(
                    colors: [palette.canvas.opacity(0.95), palette.canvas.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 18)
                .offset(y: 18)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .padding(.top, topHeaderInset)
    }
}

// MARK: - Personal Agent Away Banner

struct PersonalAgentAwayBannerView: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        if let since = store.personalAgentBriefing?.sinceLastVisit,
           (since.completed > 0 || since.autoHandled > 0) {
            let bannerKey = "\(since.completed):\(since.autoHandled)"
            if store.dismissedAwayBannerKey != bannerKey {
                let summary: String = {
                    var parts: [String] = []
                    if since.completed > 0 {
                        parts.append(OrbitL10n.fmt("%d completed", Int(since.completed)))
                    }
                    if since.autoHandled > 0 {
                        parts.append(OrbitL10n.fmt("%d handled", Int(since.autoHandled)))
                    }
                    return parts.joined(separator: " · ")
                }()
                HStack(spacing: OrbitSpacing.xs) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.presentSheetSafely(.personalAgentBriefing)
                    } label: {
                        HStack(spacing: OrbitSpacing.xs + 2) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("While you were away"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgPrimary)
                            Text(summary)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        OrbitHaptics.trigger(.light)
                        store.dismissedAwayBannerKey = bannerKey
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Dismiss"))
                }
                .padding(.leading, OrbitSpacing.md)
                .padding(.trailing, OrbitSpacing.xs)
                .background(palette.elevated)
                .overlay(alignment: .bottom) {
                    OrbitHairline()
                }
            }
        }
    }
}

// MARK: - Isolated Find-In-Chat Bar (Subscribes to Stage Revisions Only While Open)

@MainActor
private final class StageFindRevisionObserver: ObservableObject {
    let revisionPublisher: AnyPublisher<UInt64?, Never>
    let prependPublisher: AnyPublisher<UInt64, Never>

    init(stageState: OrbitStageStreamState) {
        self.revisionPublisher = stageState.$agentStage
            .map { $0?.revision }
            .removeDuplicates()
            .eraseToAnyPublisher()
        self.prependPublisher = stageState.$prependCommitVersion
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

struct StreamStageFindBarView: View {
    @ObservedObject var store: OrbitIosStore
    let stageState: OrbitStageStreamState
    let sessionKey: StageSessionKey
    @Binding var pendingScrollTargetTurnKey: String?

    @StateObject private var observer: StageFindRevisionObserver
    @Environment(\.orbitPalette) private var palette
    @State private var cachedFindMatchingTurnKeys: [String] = []
    @State private var findScanLastQuery: String = ""
    @State private var findScanTurnOrder: [String] = []
    @State private var findScanMatchesSet: Set<String> = []
    @State private var activeFindMatchIdx: Int = 0
    @FocusState private var isFindFieldFocused: Bool

    init(
        store: OrbitIosStore,
        stageState: OrbitStageStreamState,
        sessionKey: StageSessionKey,
        pendingScrollTargetTurnKey: Binding<String?>
    ) {
        self.store = store
        self.stageState = stageState
        self.sessionKey = sessionKey
        self._pendingScrollTargetTurnKey = pendingScrollTargetTurnKey
        self._observer = StateObject(wrappedValue: StageFindRevisionObserver(stageState: stageState))
    }

    var body: some View {
        let matches = cachedFindMatchingTurnKeys
        let currentIndex = matches.isEmpty ? 0 : min(activeFindMatchIdx + 1, matches.count)
        HStack(spacing: OrbitSpacing.xs) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
                TextField(OrbitL10n.tr("Find in conversation…"), text: $store.stageFindQuery)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isFindFieldFocused)
                    .submitLabel(.search)
                    .onSubmit {
                        guard !matches.isEmpty else { return }
                        OrbitHaptics.trigger(.selection)
                        activeFindMatchIdx = (activeFindMatchIdx + 1) % matches.count
                        pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
                    }
                if !store.stageFindQuery.isEmpty {
                    Text(matches.isEmpty ? "0" : "\(currentIndex)/\(matches.count)")
                        .font(OrbitTypography.meta(.medium))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize()
                        .accessibilityLabel(
                            matches.isEmpty
                                ? OrbitL10n.tr("No matches")
                                : OrbitL10n.fmt("Match %d of %d", currentIndex, matches.count)
                        )
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Button {
                guard !matches.isEmpty else { return }
                OrbitHaptics.trigger(.selection)
                activeFindMatchIdx = (activeFindMatchIdx - 1 + matches.count) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.up")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(matches.isEmpty ? palette.fgFaint : palette.fgPrimary)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .accessibilityLabel(OrbitL10n.tr("Previous match"))

            Button {
                guard !matches.isEmpty else { return }
                OrbitHaptics.trigger(.selection)
                activeFindMatchIdx = (activeFindMatchIdx + 1) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.down")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(matches.isEmpty ? palette.fgFaint : palette.fgPrimary)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .accessibilityLabel(OrbitL10n.tr("Next match"))

            Button {
                OrbitHaptics.trigger(.selection)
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
            .accessibilityLabel(OrbitL10n.tr("Close find bar"))
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(palette.elevated)
        .overlay(alignment: .bottom) { OrbitHairline() }
        .onAppear {
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
            isFindFieldFocused = true
        }
        .onDisappear {
            isFindFieldFocused = false
            resetCachedFindScanState()
        }
        .onChange(of: sessionKey) {
            activeFindMatchIdx = 0
            resetCachedFindScanState()
        }
        .onChange(of: store.stageFindQuery) { _, query in
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let firstMatch = cachedFindMatchingTurnKeys.first {
                pendingScrollTargetTurnKey = firstMatch
            }
        }
        .onReceive(observer.revisionPublisher.dropFirst()) { _ in
            recomputeFindMatchingTurnKeys(incrementalOnly: true)
        }
        .onReceive(observer.prependPublisher.dropFirst()) { _ in
            recomputeFindMatchingTurnKeys(incrementalOnly: true)
        }
    }

    private static func turnMatchesFindQuery(_ turn: FfiStageTurn, query: String) -> Bool {
        if case let .userPrompt(_, _, text, displayText, slashDirective, _, _, _, _)? = turn.userPrompt {
            let promptText = OrbitAgentLogic.resolvedUserPromptText(
                displayText: displayText,
                slashDirective: slashDirective,
                rawText: text
            )
            if promptText.range(of: query, options: .caseInsensitive) != nil {
                return true
            }
        }
        if case let .assistantMessage(_, _, text, _, _, _)? = (turn.terminalReply ?? turn.lastAssistantReply) {
            if text.range(of: query, options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }

    private func resetCachedFindScanState() {
        if !cachedFindMatchingTurnKeys.isEmpty { cachedFindMatchingTurnKeys = [] }
        if !findScanLastQuery.isEmpty { findScanLastQuery = "" }
        if !findScanTurnOrder.isEmpty { findScanTurnOrder = [] }
        if !findScanMatchesSet.isEmpty { findScanMatchesSet = [] }
        activeFindMatchIdx = 0
    }

    private func recomputeFindMatchingTurnKeys(incrementalOnly: Bool = false) {
        let q = store.stageFindQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            resetCachedFindScanState()
            return
        }
        let normalizedQuery = q.lowercased()
        let currentTurns = stageState.agentStage?.turns ?? []
        guard !currentTurns.isEmpty else {
            findScanLastQuery = normalizedQuery
            findScanTurnOrder = []
            findScanMatchesSet = []
            if !cachedFindMatchingTurnKeys.isEmpty { cachedFindMatchingTurnKeys = [] }
            activeFindMatchIdx = 0
            return
        }

        if incrementalOnly,
           normalizedQuery == findScanLastQuery,
           !findScanTurnOrder.isEmpty {
            let oldCount = findScanTurnOrder.count
            // Fast path 1: 32ms tail streaming tick — historical prefix is unchanged, so only re-scan
            // the active turn, trailing turn, and any newly appended tail turns.
            if currentTurns.count >= oldCount,
               currentTurns.first?.key == findScanTurnOrder.first {
                var dirtyIndices = IndexSet()
                for idx in max(0, oldCount - 1)..<currentTurns.count {
                    dirtyIndices.insert(idx)
                }
                if let activeKey = stageState.activeTurnKey,
                   !activeKey.isEmpty,
                   let activeIdx = currentTurns.lastIndex(where: { $0.key == activeKey }) {
                    dirtyIndices.insert(activeIdx)
                }
                var updatedSet = findScanMatchesSet
                var setMutated = currentTurns.count != oldCount
                for idx in dirtyIndices {
                    let turn = currentTurns[idx]
                    let matches = Self.turnMatchesFindQuery(turn, query: q)
                    if matches {
                        if updatedSet.insert(turn.key).inserted { setMutated = true }
                    } else if updatedSet.remove(turn.key) != nil {
                        setMutated = true
                    }
                }
                if currentTurns.count > oldCount {
                    for idx in oldCount..<currentTurns.count {
                        findScanTurnOrder.append(currentTurns[idx].key)
                    }
                } else if let lastIdx = currentTurns.indices.last,
                          findScanTurnOrder[lastIdx] != currentTurns[lastIdx].key {
                    updatedSet.remove(findScanTurnOrder[lastIdx])
                    findScanTurnOrder[lastIdx] = currentTurns[lastIdx].key
                    setMutated = true
                }
                if setMutated {
                    findScanMatchesSet = updatedSet
                    let next = currentTurns.compactMap { updatedSet.contains($0.key) ? $0.key : nil }
                    if cachedFindMatchingTurnKeys != next {
                        cachedFindMatchingTurnKeys = next
                    }
                    if next.isEmpty {
                        activeFindMatchIdx = 0
                    } else if activeFindMatchIdx >= next.count {
                        activeFindMatchIdx = next.count - 1
                    }
                }
                return
            }

            // Fast path 2: upward history prepend while Find is open — only scan prepended head turns.
            if currentTurns.count > oldCount,
               let alignedOldHead = currentTurns.firstIndex(where: { $0.key == findScanTurnOrder[0] }),
               alignedOldHead > 0,
               alignedOldHead + oldCount == currentTurns.count {
                var updatedSet = findScanMatchesSet
                for idx in 0...alignedOldHead {
                    let turn = currentTurns[idx]
                    if Self.turnMatchesFindQuery(turn, query: q) {
                        updatedSet.insert(turn.key)
                    } else {
                        updatedSet.remove(turn.key)
                    }
                }
                findScanTurnOrder = currentTurns.map(\.key)
                findScanMatchesSet = updatedSet
                let next = currentTurns.compactMap { updatedSet.contains($0.key) ? $0.key : nil }
                if cachedFindMatchingTurnKeys != next {
                    cachedFindMatchingTurnKeys = next
                }
                if next.isEmpty {
                    activeFindMatchIdx = 0
                } else if activeFindMatchIdx >= next.count {
                    activeFindMatchIdx = next.count - 1
                }
                return
            }
        }

        // Full scan when opening Find, editing the query, switching sessions, or full stage resets.
        var matchedSet = Set<String>()
        var next: [String] = []
        for turn in currentTurns where Self.turnMatchesFindQuery(turn, query: q) {
            matchedSet.insert(turn.key)
            next.append(turn.key)
        }
        findScanLastQuery = normalizedQuery
        findScanTurnOrder = currentTurns.map(\.key)
        findScanMatchesSet = matchedSet
        if cachedFindMatchingTurnKeys != next {
            cachedFindMatchingTurnKeys = next
        }
        if next.isEmpty {
            activeFindMatchIdx = 0
        } else if activeFindMatchIdx >= next.count {
            activeFindMatchIdx = next.count - 1
        }
    }
}
