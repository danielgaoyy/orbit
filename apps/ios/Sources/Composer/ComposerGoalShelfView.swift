import Combine
import SwiftUI

// MARK: - Goal Shelf Pure State Machine (1:1 Port of HarmonyOS ComposerGoalShelfModel)

public struct OrbitGoalTailTurnSnapshot: Equatable, Sendable {
    public let scopeKey: String
    public let tailTurnKey: String
    public let totalTurnCount: Int

    public init(scopeKey: String, tailTurnKey: String, totalTurnCount: Int) {
        self.scopeKey = scopeKey
        self.tailTurnKey = tailTurnKey
        self.totalTurnCount = totalTurnCount
    }
}

public struct OrbitGoalShelfState: Equatable {
    public var visibleGoal: FfiGoalRunRecord?
    public var seenLiveActiveGoalId: String?
    public var pendingSucceededSinceMs: Int64?
    public var expanded: Bool

    public static let empty = OrbitGoalShelfState(
        visibleGoal: nil,
        seenLiveActiveGoalId: nil,
        pendingSucceededSinceMs: nil,
        expanded: false
    )
}

public enum OrbitGoalShelfModel {
    /// Duration (ms) a freshly-completed goal remains visible in the shelf before auto-collapsing.
    public static let succeededAutoDismissMs: Int64 = 4_000
    /// Maximum age (ms) for a recently succeeded goal to qualify for the fresh-completion banner.
    public static let succeededFreshHandoffMs: Int64 = 10_000

    public static func isActiveOrPaused(_ status: FfiGoalStatus) -> Bool {
        switch status {
        case .running, .verifying, .paused:
            return true
        case .succeeded, .failed, .canceled:
            return false
        }
    }

    public static func countCriteria(_ goal: FfiGoalRunRecord) -> (passed: Int, total: Int) {
        let passed = goal.criteria.reduce(0) { $0 + ($1.passed ? 1 : 0) }
        return (passed: passed, total: goal.criteria.count)
    }

    public static func formatDuration(_ totalSecs: UInt64) -> String {
        if OrbitL10n.isEnglish {
            if totalSecs < 60 {
                return "\(totalSecs)s"
            }
            let mins = totalSecs / 60
            let remSecs = totalSecs % 60
            if mins < 60 {
                return remSecs > 0 ? "\(mins)m \(remSecs)s" : "\(mins)m"
            }
            let hours = mins / 60
            let remMins = mins % 60
            if hours < 24 {
                return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
            }
            let days = hours / 24
            let remHours = hours % 24
            return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
        }
        return OrbitFormatters.formatStageDuration(OrbitNumericSafety.clampedInt64Milliseconds(fromUInt64Seconds: totalSecs))
    }

    /// Computes active elapsed seconds matching Desktop & HarmonyOS verbatim:
    /// - While `.running` / `.verifying`, adds live delta since `updatedAtMs` to `activeDurationSecs`
    ///   (or falls back to `startedAtMs` when `activeDurationSecs == 0`).
    /// - While `.paused` or finished, freezes cleanly at `activeDurationSecs` (or `finishedAtMs - startedAtMs`).
    public static func resolveElapsedSecs(_ goal: FfiGoalRunRecord, nowMs: UInt64) -> UInt64 {
        let recorded = goal.activeDurationSecs
        if goal.status == .running || goal.status == .verifying {
            if recorded > 0 {
                let deltaMs = nowMs > goal.updatedAtMs ? (nowMs - goal.updatedAtMs) : 0
                return recorded + (deltaMs / 1000)
            }
            let anchor = goal.updatedAtMs > goal.startedAtMs ? goal.startedAtMs : goal.updatedAtMs
            let deltaMs = nowMs > anchor ? (nowMs - anchor) : 0
            return deltaMs / 1000
        }
        if recorded > 0 {
            return recorded
        }
        let endMs: UInt64
        if let finished = goal.finishedAtMs, finished > 0 {
            endMs = finished
        } else {
            endMs = goal.updatedAtMs
        }
        let deltaMs = endMs > goal.startedAtMs ? (endMs - goal.startedAtMs) : 0
        return deltaMs / 1000
    }

    public static func detectNewTurnAppendedForScope(
        prev: OrbitGoalTailTurnSnapshot?,
        scopeKey: String,
        tailTurnKey: String,
        totalTurnCount: Int
    ) -> Bool {
        guard let prev,
              prev.scopeKey == scopeKey,
              !prev.tailTurnKey.isEmpty,
              !tailTurnKey.isEmpty else {
            return false
        }
        return tailTurnKey != prev.tailTurnKey && totalTurnCount >= prev.totalTurnCount
    }

    public static func selectSessionGoalRun(
        hostDetailGoals: [FfiGoalRunRecord],
        storeGoals: [FfiGoalRunRecord],
        agentId: String
    ) -> FfiGoalRunRecord? {
        guard !agentId.isEmpty else { return nil }
        let hasMatch = hostDetailGoals.contains { $0.agentId == agentId }
            || storeGoals.contains { $0.agentId == agentId }
        guard hasMatch else { return nil }
        var mergedById: [String: FfiGoalRunRecord] = [:]
        for goal in hostDetailGoals where goal.agentId == agentId {
            mergedById[goal.goalId] = goal
        }
        for goal in storeGoals where goal.agentId == agentId {
            if let existing = mergedById[goal.goalId] {
                if goal.updatedAtMs >= existing.updatedAtMs {
                    mergedById[goal.goalId] = goal
                }
            } else {
                mergedById[goal.goalId] = goal
            }
        }
        guard !mergedById.isEmpty else { return nil }

        var activeMatch: FfiGoalRunRecord? = nil
        var latestMatch: FfiGoalRunRecord? = nil
        for goal in mergedById.values {
            if isActiveOrPaused(goal.status) {
                if let current = activeMatch {
                    if isNewerGoal(goal, than: current) {
                        activeMatch = goal
                    }
                } else {
                    activeMatch = goal
                }
            }
            if let current = latestMatch {
                if isNewerGoal(goal, than: current) {
                    latestMatch = goal
                }
            } else {
                latestMatch = goal
            }
        }
        return activeMatch ?? latestMatch
    }

    private static func isNewerGoal(_ candidate: FfiGoalRunRecord, than incumbent: FfiGoalRunRecord) -> Bool {
        if candidate.updatedAtMs != incumbent.updatedAtMs {
            return candidate.updatedAtMs > incumbent.updatedAtMs
        }
        return candidate.goalId > incumbent.goalId
    }

    public static func reconcile(
        prev: OrbitGoalShelfState,
        goal: FfiGoalRunRecord?,
        nowMs: Int64,
        dismissedGoalIds: Set<String>,
        newTurnStarted: Bool
    ) -> (state: OrbitGoalShelfState, autoDismissGoalId: String?) {
        guard let goal else {
            return (.empty, nil)
        }

        let isSameGoal = prev.visibleGoal?.goalId == goal.goalId
        let nextExpanded = isSameGoal ? prev.expanded : false

        if dismissedGoalIds.contains(goal.goalId) {
            return (
                OrbitGoalShelfState(
                    visibleGoal: nil,
                    seenLiveActiveGoalId: prev.seenLiveActiveGoalId == goal.goalId ? nil : prev.seenLiveActiveGoalId,
                    pendingSucceededSinceMs: nil,
                    expanded: false
                ),
                nil
            )
        }

        if isActiveOrPaused(goal.status) {
            return (
                OrbitGoalShelfState(
                    visibleGoal: goal,
                    seenLiveActiveGoalId: goal.goalId,
                    pendingSucceededSinceMs: nil,
                    expanded: nextExpanded
                ),
                nil
            )
        }

        if goal.status == .succeeded {
            let wasObservedLive = prev.seenLiveActiveGoalId == goal.goalId
            let alreadyShowingThis = isSameGoal && prev.visibleGoal != nil
            let finishedMsRaw: UInt64 = {
                if let fin = goal.finishedAtMs, fin > 0 { return fin }
                return goal.updatedAtMs
            }()
            let finishedMs = Int64(min(finishedMsRaw, UInt64(Int64.max)))
            let isFreshHandoff = finishedMs > 0
                && nowMs >= finishedMs
                && (nowMs - finishedMs) <= succeededFreshHandoffMs

            if !wasObservedLive && !alreadyShowingThis && !isFreshHandoff {
                return (
                    OrbitGoalShelfState(
                        visibleGoal: nil,
                        seenLiveActiveGoalId: prev.seenLiveActiveGoalId,
                        pendingSucceededSinceMs: nil,
                        expanded: false
                    ),
                    nil
                )
            }

            if newTurnStarted {
                return (.empty, goal.goalId)
            }

            let sinceMs = (isSameGoal ? prev.pendingSucceededSinceMs : nil) ?? nowMs
            if !nextExpanded && (nowMs - sinceMs) >= succeededAutoDismissMs {
                return (.empty, goal.goalId)
            }

            return (
                OrbitGoalShelfState(
                    visibleGoal: goal,
                    seenLiveActiveGoalId: goal.goalId,
                    pendingSucceededSinceMs: sinceMs,
                    expanded: nextExpanded
                ),
                nil
            )
        }

        // `.failed` / `.canceled`
        return (
            OrbitGoalShelfState(
                visibleGoal: nil,
                seenLiveActiveGoalId: prev.seenLiveActiveGoalId == goal.goalId ? nil : prev.seenLiveActiveGoalId,
                pendingSucceededSinceMs: nil,
                expanded: false
            ),
            nil
        )
    }
}

// MARK: - Isolated Live Elapsed Clock Leaf & Tactile Button Styles

/// Isolated leaf subview so 1 Hz elapsed ticks only re-render the single duration label
/// instead of invalidating the entire goal shelf card and `ViewThatFits` measurement.
private struct GoalElapsedText: View {
    let goal: FfiGoalRunRecord
    let color: Color

    private var isLive: Bool {
        goal.status == .running || goal.status == .verifying
    }

    var body: some View {
        if isLive {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                elapsedLabel(now: context.date)
            }
        } else {
            elapsedLabel(now: Date())
        }
    }

    private func elapsedLabel(now: Date) -> some View {
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        let secs = OrbitGoalShelfModel.resolveElapsedSecs(goal, nowMs: nowMs)
        return Text(OrbitGoalShelfModel.formatDuration(secs))
            .font(OrbitTypography.code(.regular).monospacedDigit())
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
    }
}

private struct GoalShelfPressStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97
    var pressedOpacity: Double = 0.80

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

// MARK: - Composer Goal Shelf View (H-28)

/// Compact docked shelf above `OmniComposerView` displaying active, verifying, paused, or
/// freshly-completed `/goal` runs with step/criteria progress, semantic status pill, and quick controls.
struct ComposerGoalShelfView: View {
    private struct GoalShelfInput: Equatable {
        let scopeKey: String
        let goal: FfiGoalRunRecord?
        let isDismissed: Bool

        static let empty = GoalShelfInput(scopeKey: "::", goal: nil, isDismissed: false)
    }

    let store: OrbitIosStore
    @Binding private var isEditing: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.displayScale) private var displayScale

    @State private var shelfState: OrbitGoalShelfState = .empty
    @State private var cachedInput: GoalShelfInput = .empty
    @State private var hasSyncedOnce: Bool = false
    @State private var lastTailTurn: OrbitGoalTailTurnSnapshot? = nil
    @State private var autoDismissTask: Task<Void, Never>? = nil

    @State private var isConfirmingStop: Bool = false
    @State private var pendingControlAction: FfiGoalControlAction? = nil
    @State private var controlGeneration: UInt64 = 0
    @State private var controlTask: Task<Void, Never>? = nil

    @State private var editHostId: String = ""
    @State private var editAgentId: String = ""
    @State private var editGoalId: String = ""
    @State private var editObjective: String = ""
    @State private var editCriteriaText: String = ""
    @State private var editVerifyCommand: String = ""
    @State private var editHadVerifyCommand: Bool = false
    @State private var editMaxIterationsText: String = ""
    @State private var isSavingEdit: Bool = false
    @State private var editGeneration: UInt64 = 0
    @State private var saveEditTask: Task<Void, Never>? = nil

    init(store: OrbitIosStore, isEditing: Binding<Bool>) {
        self.store = store
        self._isEditing = isEditing
    }

    private struct GoalStageSignal: Equatable {
        let goalId: String?
        let tailTurnKey: String?
        let isTurnActive: Bool
    }

    private var deduplicatedStageSignalPublisher: AnyPublisher<GoalStageSignal, Never> {
        let activeGoalId = shelfState.visibleGoal?.goalId ?? cachedInput.goal?.goalId
        return store.stageState.$agentStage
            .map { stage in
                let tailKey = stage?.turns.last?.key
                let isTurnActive = stage?.agent?.isForegroundRunning == true
                    || stage?.turns.last?.hasActiveItem == true
                return GoalStageSignal(
                    goalId: activeGoalId,
                    tailTurnKey: tailKey,
                    isTurnActive: isTurnActive
                )
            }
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
    }

    var body: some View {
        Group {
            if let goal = shelfState.visibleGoal {
                shelfCard(for: goal)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity)
                    )
            }
        }
        .animation(
            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
            value: shelfState.visibleGoal?.goalId
        )
        .sheet(isPresented: $isEditing, onDismiss: cancelEditing) {
            goalEditorSheet
        }
        .confirmationDialog(
            OrbitL10n.tr("Stop this goal run?"),
            isPresented: $isConfirmingStop,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Stop Goal"), role: .destructive) {
                if let goal = shelfState.visibleGoal {
                    executeGoalControl(goal: goal, action: .cancel)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Stopping this goal run cancels remaining iterations."))
        }
        .onAppear {
            let hostId = store.selectedHostId
            let agentId = store.selectedAgentId
            lastTailTurn = captureTailTurnSnapshot(
                hostId: hostId,
                agentId: agentId,
                stage: store.stageState.agentStage,
                totalTurnCount: store.stageState.totalTurnCount
            )
            handleScopeOrGoalUpdate(
                hostId: hostId,
                agentId: agentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                currentHostDetail: store.currentHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onDisappear {
            cancelAllTasks()
            pendingControlAction = nil
            isConfirmingStop = false
        }
        .onReceive(store.$selectedHostId.removeDuplicates().dropFirst()) { nextHostId in
            handleScopeOrGoalUpdate(
                hostId: nextHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                currentHostDetail: store.currentHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(store.$selectedAgentId.removeDuplicates().dropFirst()) { nextAgentId in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: nextAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                currentHostDetail: store.currentHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(store.$goalRuns.dropFirst()) { nextGoalRuns in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: nextGoalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                currentHostDetail: store.currentHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(store.$hostDetailsByHostId.dropFirst()) { nextDetails in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: nextDetails,
                currentHostDetail: store.currentHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(store.$currentHostDetail.dropFirst()) { nextCurrentDetail in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                currentHostDetail: nextCurrentDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(store.composerState.$dismissedGoalIds.removeDuplicates().dropFirst()) { nextDismissedIds in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                currentHostDetail: store.currentHostDetail,
                dismissedIds: nextDismissedIds
            )
        }
        .onReceive(deduplicatedStageSignalPublisher) { _ in
            guard shelfState.visibleGoal != nil || cachedInput.goal != nil else { return }
            handleStageUpdate(
                stage: store.stageState.agentStage,
                totalTurnCount: store.stageState.totalTurnCount
            )
        }
        .onReceive(store.stageState.$totalTurnCount.removeDuplicates().dropFirst()) { nextTotalCount in
            guard shelfState.visibleGoal != nil || cachedInput.goal != nil else { return }
            handleStageUpdate(
                stage: store.stageState.agentStage,
                totalTurnCount: nextTotalCount
            )
        }
        .onReceive(store.$goalEditorRequestNonce.dropFirst()) { _ in
            if let goal = store.activeGoalRunForSelectedAgent ?? cachedInput.goal ?? resolveCurrentSessionGoal() {
                beginEditing(goal)
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Replace active goal?"),
            isPresented: Binding(
                get: { store.pendingGoalReplaceConfirmation != nil },
                set: { if !$0 { store.pendingGoalReplaceConfirmation = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pending = store.pendingGoalReplaceConfirmation {
                Button(OrbitL10n.tr("Replace Goal"), role: .destructive) {
                    let confirmAction = pending.onConfirm
                    store.pendingGoalReplaceConfirmation = nil
                    confirmAction()
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                store.pendingGoalReplaceConfirmation = nil
            }
        } message: {
            if let pending = store.pendingGoalReplaceConfirmation {
                Text(OrbitL10n.fmt(
                    "Replace \"%@\" with \"%@\"?",
                    pending.currentGoal.objective,
                    pending.newObjective
                ))
            }
        }
    }

    // MARK: - Shelf Card UI

    private func shelfCard(for goal: FfiGoalRunRecord) -> some View {
        let criteriaCounts = OrbitGoalShelfModel.countCriteria(goal)

        return VStack(alignment: .leading, spacing: 0) {
            // Compact single-line header row (both disclosure & dismiss >= 44pt touch target)
            HStack(spacing: 0) {
                Button {
                    toggleExpanded()
                } label: {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        statusLeadingGlyph(for: goal.status)
                            .accessibilityHidden(true)

                        statusPill(for: goal.status)

                        Text(goal.objective)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        if criteriaCounts.total > 0 {
                            Text("\(criteriaCounts.passed)/\(criteriaCounts.total)")
                                .font(OrbitTypography.code(.medium).monospacedDigit())
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .fixedSize()
                        } else if goal.maxIterations > 0 {
                            Text("#\(goal.currentIteration)/\(goal.maxIterations)")
                                .font(OrbitTypography.code(.medium).monospacedDigit())
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .fixedSize()
                        }

                        GoalElapsedText(goal: goal, color: palette.fgMuted)

                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .rotationEffect(.degrees(shelfState.expanded ? 180 : 0))
                            .animation(
                                OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                                value: shelfState.expanded
                            )
                            .accessibilityHidden(true)
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.xs)
                    .padding(.vertical, OrbitSpacing.sm)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(GoalShelfPressStyle(pressedScale: 1.0, pressedOpacity: 0.72))
                .accessibilityLabel(goalHeaderAccessibilityLabel(goal: goal))
                .accessibilityHint(
                    shelfState.expanded
                        ? OrbitL10n.tr("Collapse goal details")
                        : OrbitL10n.tr("Expand goal details")
                )

                Button {
                    dismissCurrentGoal()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(GoalShelfPressStyle(pressedScale: 0.92, pressedOpacity: 0.65))
                .accessibilityLabel(OrbitL10n.tr("Dismiss goal shelf"))
            }
            .zIndex(1)

            if shelfState.expanded {
                VStack(alignment: .leading, spacing: 0) {
                    OrbitHairline()
                    expandedGoalBody(for: goal)
                }
                .transition(.orbitDisclosure(reduceMotion: reduceMotion, fadeWhenReduced: true))
            }
        }
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous)
                .strokeBorder(
                    palette.borderDefault,
                    lineWidth: OrbitDockMetrics.cardBorderWidth(isDark: palette.isDark)
                )
        )
        .shadow(
            color: OrbitDockMetrics.cardShadowColor(palette: palette),
            radius: OrbitDockMetrics.cardShadowRadius,
            y: OrbitDockMetrics.cardShadowY
        )
    }

    @ViewBuilder
    private func statusLeadingGlyph(for status: FfiGoalStatus) -> some View {
        switch status {
        case .running, .verifying:
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 12.5)
        case .paused:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.warning)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.direct)
        case .failed, .canceled:
            Image(systemName: "target")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func statusPill(for status: FfiGoalStatus) -> some View {
        let label = statusLabel(for: status)
        let fg: Color
        let bg: Color
        switch status {
        case .succeeded:
            fg = palette.direct
            bg = palette.direct.opacity(0.12)
        case .paused:
            fg = palette.warning
            bg = palette.warning.opacity(0.12)
        case .verifying:
            fg = palette.accentSky
            bg = palette.accentSky.opacity(0.12)
        case .running, .failed, .canceled:
            fg = palette.fgSecondary
            bg = palette.subtleFill
        }
        return Text(label)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(bg, in: Capsule())
            .fixedSize()
    }

    private func statusLabel(for status: FfiGoalStatus) -> String {
        switch status {
        case .verifying:
            return OrbitL10n.tr("Verifying")
        case .paused:
            return OrbitL10n.tr("Paused")
        case .succeeded:
            return OrbitL10n.tr("Goal Complete")
        case .running, .failed, .canceled:
            return OrbitL10n.tr("Goal")
        }
    }

    private func expandedGoalBody(for goal: FfiGoalRunRecord) -> some View {
        let showActions = goal.status != .succeeded
        let isControlBusy = pendingControlAction != nil

        return VStack(alignment: .leading, spacing: showActions ? OrbitSpacing.xs : OrbitSpacing.sm) {
            ViewThatFits(in: .vertical) {
                goalDetails(for: goal)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    goalDetails(for: goal)
                }
                .scrollDismissesKeyboard(.never)
            }
            .frame(maxHeight: verticalSizeClass == .compact ? 96 : 156)

            if showActions {
                HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                    OrbitFlowLayout(spacing: OrbitSpacing.sm, rowSpacing: 0, alignment: .leading) {
                        if goal.status == .paused {
                            actionCapsuleButton(
                                title: OrbitL10n.tr("Resume"),
                                weight: .semibold,
                                foreground: palette.onPrimary,
                                background: palette.primary,
                                isBusy: pendingControlAction == .resume,
                                isDisabled: isControlBusy
                            ) {
                                executeGoalControl(goal: goal, action: .resume)
                            }
                        } else {
                            actionCapsuleButton(
                                title: OrbitL10n.tr("Pause"),
                                weight: .medium,
                                foreground: palette.fgPrimary,
                                background: palette.subtleFill,
                                isBusy: pendingControlAction == .pause,
                                isDisabled: isControlBusy
                            ) {
                                executeGoalControl(goal: goal, action: .pause)
                            }
                        }

                        actionCapsuleButton(
                            title: OrbitL10n.tr("Stop"),
                            weight: .medium,
                            foreground: palette.danger,
                            background: palette.danger.opacity(0.11),
                            isBusy: pendingControlAction == .cancel,
                            isDisabled: isControlBusy
                        ) {
                            OrbitHaptics.trigger(.warning)
                            isConfirmingStop = true
                        }

                        if let vc = goal.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !vc.isEmpty,
                           goal.status == .running || goal.status == .paused {
                            actionCapsuleButton(
                                title: OrbitL10n.tr("Verify"),
                                weight: .medium,
                                foreground: palette.fgPrimary,
                                background: palette.subtleFill,
                                isBusy: pendingControlAction == .verifyNow,
                                isDisabled: isControlBusy
                            ) {
                                executeGoalControl(goal: goal, action: .verifyNow)
                            }
                        }

                        actionCapsuleButton(
                            title: OrbitL10n.tr("Edit"),
                            weight: .medium,
                            foreground: palette.fgSecondary,
                            background: palette.subtleFill,
                            isBusy: false,
                            isDisabled: isControlBusy
                        ) {
                            beginEditing(goal)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if goal.maxIterations > 0 {
                        Text("#\(goal.currentIteration)/\(goal.maxIterations)")
                            .font(OrbitTypography.code(.regular).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityLabel(
                                OrbitL10n.fmt(
                                    "Iteration %d of %d",
                                    Int(goal.currentIteration),
                                    Int(goal.maxIterations)
                                )
                            )
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.md)
        .padding(.bottom, showActions ? 6 : OrbitSpacing.md)
    }

    /// Visually `>=32pt` capsule with symmetric vertical padding centered inside a `>=44x44pt` hit target.
    private func actionCapsuleButton(
        title: String,
        weight: Font.Weight,
        foreground: Color,
        background: Color,
        isBusy: Bool,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isBusy {
                    OrbitSpinnerRingView(color: foreground, size: 11)
                }
                Text(title)
                    .font(OrbitTypography.meta(weight))
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, 6)
            .frame(minHeight: 32)
            .background(background, in: Capsule())
            .opacity(isDisabled && !isBusy ? 0.55 : 1.0)
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(GoalShelfPressStyle())
        .disabled(isDisabled)
    }

    private func goalDetails(for goal: FfiGoalRunRecord) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(goal.objective)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if goal.status == .paused,
               let reason = goal.pauseReason?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                Text(reason)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !goal.criteria.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(goal.criteria.enumerated()), id: \.offset) { _, criterion in
                        HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.sm) {
                            Image(systemName: criterion.passed ? "checkmark.circle.fill" : "circle")
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(criterion.passed ? palette.direct : palette.fgMuted)
                                .accessibilityHidden(true)

                            Text(criterion.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(criterion.passed ? palette.fgMuted : palette.fgPrimary)
                                .strikethrough(criterion.passed)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(criterion.label)
                        .accessibilityValue(
                            criterion.passed
                                ? OrbitL10n.tr("Completed")
                                : OrbitL10n.tr("Pending")
                        )
                    }
                }
            }

            if let vc = goal.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !vc.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.xs) {
                    Image(systemName: "terminal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                    Text(vc)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }

            if let output = goal.lastVerifyOutput?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty {
                Text(output)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(goal.status == .succeeded ? palette.direct : palette.fgMuted)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var goalEditorSheet: some View {
        NavigationStack {
            Form {
                Section(OrbitL10n.tr("Objective")) {
                    TextField(OrbitL10n.tr("Goal objective"), text: $editObjective, axis: .vertical)
                        .lineLimit(1...4)
                }
                .listRowBackground(palette.elevated)

                Section(OrbitL10n.tr("Criteria (one per line)")) {
                    TextField(OrbitL10n.tr("Acceptance criteria…"), text: $editCriteriaText, axis: .vertical)
                        .lineLimit(3...8)
                }
                .listRowBackground(palette.elevated)

                Section(OrbitL10n.tr("Verification Command (optional)")) {
                    TextField(OrbitL10n.tr("e.g. cargo test --workspace"), text: $editVerifyCommand)
                        .font(OrbitTypography.code(.regular))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .listRowBackground(palette.elevated)

                Section(OrbitL10n.tr("Max Iterations (1–200)")) {
                    TextField("25", text: $editMaxIterationsText)
                        .keyboardType(.numberPad)
                        .font(OrbitTypography.code(.regular).monospacedDigit())
                }
                .listRowBackground(palette.elevated)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(palette.groupedCanvas)
            .navigationTitle(OrbitL10n.tr("Edit Goal"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(OrbitL10n.tr("Cancel"), action: cancelEditing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSavingEdit ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save")) {
                        if let goal = cachedInput.goal ?? resolveCurrentSessionGoal() {
                            saveGoalEdits(goal)
                        }
                    }
                    .disabled(isSavingEdit || editObjective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .environment(\.orbitPalette, palette)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isSavingEdit)
    }

    // MARK: - Narrow Input Projection & Reconciliation

    private func currentNowMs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    }

    private func resolveDetailGoals(
        hostId: String?,
        detailsByHostId: [String: FfiHostDetail],
        currentHostDetail: FfiHostDetail?
    ) -> [FfiGoalRunRecord] {
        if let hostId, !hostId.isEmpty {
            if let cached = detailsByHostId[hostId] {
                return cached.goalRuns
            }
            if currentHostDetail?.host.hostId == hostId {
                return currentHostDetail?.goalRuns ?? []
            }
            return []
        }
        return currentHostDetail?.goalRuns ?? []
    }

    private func resolveCurrentSessionGoal() -> FfiGoalRunRecord? {
        guard let aid = store.selectedAgentId, !aid.isEmpty else { return nil }
        let detailGoals = resolveDetailGoals(
            hostId: store.selectedHostId,
            detailsByHostId: store.hostDetailsByHostId,
            currentHostDetail: store.currentHostDetail
        )
        return OrbitGoalShelfModel.selectSessionGoalRun(
            hostDetailGoals: detailGoals,
            storeGoals: store.goalRuns,
            agentId: aid
        )
    }

    private func captureTailTurnSnapshot(
        hostId: String?,
        agentId: String?,
        stage: FfiAgentStage?,
        totalTurnCount: UInt32
    ) -> OrbitGoalTailTurnSnapshot {
        let hid = hostId ?? ""
        let aid = agentId ?? ""
        let scopeKey = "\(hid)::\(aid)"
        let matchesScope: Bool = {
            guard let stage else { return false }
            if !stage.hostId.isEmpty && stage.hostId != hid { return false }
            if let stageAgentId = stage.agent?.agentId, !stageAgentId.isEmpty, stageAgentId != aid {
                return false
            }
            return true
        }()
        guard matchesScope, let stage else {
            return OrbitGoalTailTurnSnapshot(scopeKey: scopeKey, tailTurnKey: "", totalTurnCount: 0)
        }
        let turns = stage.turns
        let tailKey = turns.last?.key ?? ""
        let resolvedCount = max(Int(totalTurnCount), turns.count)
        return OrbitGoalTailTurnSnapshot(
            scopeKey: scopeKey,
            tailTurnKey: tailKey,
            totalTurnCount: resolvedCount
        )
    }

    private func handleScopeOrGoalUpdate(
        hostId: String?,
        agentId: String?,
        goalRuns: [FfiGoalRunRecord],
        detailsByHostId: [String: FfiHostDetail],
        currentHostDetail: FfiHostDetail?,
        dismissedIds: [String]
    ) {
        let nextScopeKey = "\(hostId ?? "")::\(agentId ?? "")"
        let goal: FfiGoalRunRecord? = {
            guard let aid = agentId, !aid.isEmpty else { return nil }
            let detailGoals = resolveDetailGoals(
                hostId: hostId,
                detailsByHostId: detailsByHostId,
                currentHostDetail: currentHostDetail
            )
            return OrbitGoalShelfModel.selectSessionGoalRun(
                hostDetailGoals: detailGoals,
                storeGoals: goalRuns,
                agentId: aid
            )
        }()
        // Evaluate explicit membership rather than dismissed count so capping at 64 entries
        // never masks newly dismissed goals.
        let isDismissed = goal.map { dismissedIds.contains($0.goalId) } ?? false
        let nextInput = GoalShelfInput(
            scopeKey: nextScopeKey,
            goal: goal,
            isDismissed: isDismissed
        )

        if hasSyncedOnce && nextScopeKey != cachedInput.scopeKey {
            cancelAllTasks()
            cancelEditing()
            pendingControlAction = nil
            isConfirmingStop = false
            if shelfState != .empty {
                shelfState = .empty
            }
            lastTailTurn = captureTailTurnSnapshot(
                hostId: hostId,
                agentId: agentId,
                stage: store.stageState.agentStage,
                totalTurnCount: store.stageState.totalTurnCount
            )
        } else if hasSyncedOnce && nextInput == cachedInput {
            return
        }

        hasSyncedOnce = true
        cachedInput = nextInput
        syncGoalShelf(input: nextInput, hostId: hostId, agentId: agentId, newTurnStarted: false)
    }

    private func handleStageUpdate(stage: FfiAgentStage?, totalTurnCount: UInt32) {
        let nextSnap = captureTailTurnSnapshot(
            hostId: store.selectedHostId,
            agentId: store.selectedAgentId,
            stage: stage,
            totalTurnCount: totalTurnCount
        )
        guard nextSnap != lastTailTurn else { return }
        let appended = OrbitGoalShelfModel.detectNewTurnAppendedForScope(
            prev: lastTailTurn,
            scopeKey: nextSnap.scopeKey,
            tailTurnKey: nextSnap.tailTurnKey,
            totalTurnCount: nextSnap.totalTurnCount
        )
        lastTailTurn = nextSnap
        if appended && shelfState.visibleGoal?.status == .succeeded {
            syncGoalShelf(
                input: cachedInput,
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                newTurnStarted: true
            )
        }
    }

    private func syncGoalShelf(
        input: GoalShelfInput,
        hostId: String?,
        agentId: String?,
        newTurnStarted: Bool
    ) {
        let goal = input.goal
        if isEditing && (
            goal == nil
                || goal?.goalId != editGoalId
                || goal?.status == .succeeded
                || hostId != editHostId
                || agentId != editAgentId
        ) {
            cancelEditing()
        }

        if isConfirmingStop && (goal == nil || goal?.status == .succeeded || input.isDismissed) {
            isConfirmingStop = false
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let dismissedSet: Set<String> = {
            guard input.isDismissed, let gid = goal?.goalId else { return [] }
            return [gid]
        }()
        let result = OrbitGoalShelfModel.reconcile(
            prev: shelfState,
            goal: goal,
            nowMs: nowMs,
            dismissedGoalIds: dismissedSet,
            newTurnStarted: newTurnStarted
        )
        if shelfState != result.state {
            shelfState = result.state
        }
        if let autoDismissId = result.autoDismissGoalId {
            cancelEditing()
            isConfirmingStop = false
            cachedInput = GoalShelfInput(
                scopeKey: input.scopeKey,
                goal: input.goal,
                isDismissed: true
            )
            store.composerState.dismissGoalInShelf(autoDismissId)
        }
        scheduleAutoDismissIfNeeded(nowMs: nowMs)
    }

    private func cancelAllTasks() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        controlGeneration &+= 1
        controlTask?.cancel()
        controlTask = nil
        editGeneration &+= 1
        saveEditTask?.cancel()
        saveEditTask = nil
    }

    private func scheduleAutoDismissIfNeeded(nowMs: Int64) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        guard let visible = shelfState.visibleGoal,
              visible.status == .succeeded,
              let sinceMs = shelfState.pendingSucceededSinceMs,
              !shelfState.expanded else {
            return
        }
        let elapsed = max(0, nowMs - sinceMs)
        let remainingMs = max(0, OrbitGoalShelfModel.succeededAutoDismissMs - elapsed) + 25
        let capturedGoalId = visible.goalId
        autoDismissTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: UInt64(remainingMs) * 1_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, shelfState.visibleGoal?.goalId == capturedGoalId else { return }
            syncGoalShelf(
                input: cachedInput,
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                newTurnStarted: false
            )
        }
    }

    // MARK: - Actions

    private func executeGoalControl(goal: FfiGoalRunRecord, action: FfiGoalControlAction) {
        guard pendingControlAction == nil else { return }
        guard let targetHostId = store.selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetHostId.isEmpty else {
            return
        }
        let targetAgentId = store.selectedAgentId ?? ""
        let targetGoalId = goal.goalId

        controlGeneration &+= 1
        let capturedGen = controlGeneration
        pendingControlAction = action
        OrbitHaptics.trigger(action == .cancel ? .action : .selection)

        controlTask?.cancel()
        controlTask = Task { @MainActor in
            defer {
                if controlGeneration == capturedGen {
                    pendingControlAction = nil
                }
            }

            let outcome = await store.runScopedCoreRpc(hostId: targetHostId) { core, hid in
                try core.controlGoalRun(hostId: hid, goalId: targetGoalId, action: action)
            }
            guard !Task.isCancelled,
                  controlGeneration == capturedGen,
                  store.selectedHostId == targetHostId,
                  store.selectedAgentId == targetAgentId else {
                return
            }

            switch outcome {
            case let .success(updated):
                if let idx = store.goalRuns.firstIndex(where: { $0.goalId == updated.goalId }) {
                    store.goalRuns[idx] = updated
                } else {
                    store.goalRuns.insert(updated, at: 0)
                }
                OrbitHaptics.trigger(.success)
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    private func toggleExpanded() {
        let nextExpanded = !shelfState.expanded
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            shelfState.expanded = nextExpanded
            if !nextExpanded {
                isConfirmingStop = false
                cancelEditing()
            }
        }
        if nextExpanded {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        } else {
            scheduleAutoDismissIfNeeded(nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        }
    }

    private func dismissCurrentGoal() {
        guard let goal = shelfState.visibleGoal else { return }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        controlGeneration &+= 1
        controlTask?.cancel()
        controlTask = nil
        pendingControlAction = nil
        isConfirmingStop = false
        cancelEditing()
        cachedInput = GoalShelfInput(
            scopeKey: cachedInput.scopeKey,
            goal: cachedInput.goal,
            isDismissed: true
        )
        store.composerState.dismissGoalInShelf(goal.goalId)
        shelfState = .empty
        OrbitHaptics.trigger(.light)
    }

    private func beginEditing(_ goal: FfiGoalRunRecord) {
        editGeneration &+= 1
        saveEditTask?.cancel()
        saveEditTask = nil
        editHostId = store.selectedHostId ?? ""
        editAgentId = store.selectedAgentId ?? ""
        editGoalId = goal.goalId
        editObjective = goal.objective
        editCriteriaText = goal.criteria.map(\.label).joined(separator: "\n")
        let vc = goal.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        editVerifyCommand = vc
        editHadVerifyCommand = !vc.isEmpty
        editMaxIterationsText = goal.maxIterations > 0 ? "\(goal.maxIterations)" : ""
        isEditing = true
        isSavingEdit = false
        OrbitHaptics.trigger(.light)
    }

    private func cancelEditing() {
        editGeneration &+= 1
        saveEditTask?.cancel()
        saveEditTask = nil
        if isEditing { isEditing = false }
        if isSavingEdit { isSavingEdit = false }
        if !editHostId.isEmpty { editHostId = "" }
        if !editAgentId.isEmpty { editAgentId = "" }
        if !editGoalId.isEmpty { editGoalId = "" }
        if !editObjective.isEmpty { editObjective = "" }
        if !editCriteriaText.isEmpty { editCriteriaText = "" }
        if !editVerifyCommand.isEmpty { editVerifyCommand = "" }
        if editHadVerifyCommand { editHadVerifyCommand = false }
        if !editMaxIterationsText.isEmpty { editMaxIterationsText = "" }
    }

    private func isEditingCurrentGoal(_ goal: FfiGoalRunRecord) -> Bool {
        isEditing
            && editGoalId == goal.goalId
            && editHostId == (store.selectedHostId ?? "")
            && editAgentId == (store.selectedAgentId ?? "")
    }

    private func saveGoalEdits(_ goal: FfiGoalRunRecord) {
        guard !isSavingEdit, isEditingCurrentGoal(goal) else { return }
        let targetHostId = editHostId
        let targetAgentId = editAgentId
        let targetGoalId = editGoalId
        let gen = editGeneration
        let cleanObjective = editObjective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetHostId.isEmpty, !targetGoalId.isEmpty, !cleanObjective.isEmpty else { return }
        let cleanCriteria = editCriteriaText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let cleanVerify = editVerifyCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldClearVerify = editHadVerifyCommand && cleanVerify.isEmpty
        let parsedMaxIter: UInt32? = {
            let trimmed = editMaxIterationsText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let n = UInt32(trimmed), n >= 1 else { return nil }
            return min(n, 200)
        }()

        isSavingEdit = true
        saveEditTask?.cancel()
        saveEditTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: targetHostId) { core, hid in
                try core.updateGoalRun(
                    hostId: hid,
                    goalId: targetGoalId,
                    objective: cleanObjective,
                    criteria: cleanCriteria,
                    verifyCommand: cleanVerify.isEmpty ? nil : cleanVerify,
                    clearVerifyCommand: shouldClearVerify,
                    maxIterations: parsedMaxIter,
                    maxDurationSecs: nil
                )
            }
            guard !Task.isCancelled,
                  gen == editGeneration,
                  store.selectedHostId == targetHostId,
                  store.selectedAgentId == targetAgentId else {
                if gen == editGeneration {
                    isSavingEdit = false
                }
                return
            }
            isSavingEdit = false
            switch outcome {
            case let .success(updated):
                if let idx = store.goalRuns.firstIndex(where: { $0.goalId == updated.goalId }) {
                    store.goalRuns[idx] = updated
                } else {
                    store.goalRuns.insert(updated, at: 0)
                }
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Goal updated"))
                cancelEditing()
            case .stale:
                cancelEditing()
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    private func goalHeaderAccessibilityLabel(goal: FfiGoalRunRecord) -> String {
        let status = statusLabel(for: goal.status)
        let counts = OrbitGoalShelfModel.countCriteria(goal)
        let elapsedText = OrbitGoalShelfModel.formatDuration(
            OrbitGoalShelfModel.resolveElapsedSecs(goal, nowMs: currentNowMs())
        )
        if counts.total > 0 {
            return "\(status): \(goal.objective), \(counts.passed) / \(counts.total), \(elapsedText)"
        }
        if goal.maxIterations > 0 {
            let iter = OrbitL10n.fmt(
                "Iteration %d of %d",
                Int(goal.currentIteration),
                Int(goal.maxIterations)
            )
            return "\(status): \(goal.objective), \(iter), \(elapsedText)"
        }
        return "\(status): \(goal.objective), \(elapsedText)"
    }
}
