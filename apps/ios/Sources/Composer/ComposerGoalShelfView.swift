import Combine
import SwiftUI

// MARK: - Persistent Combine Publisher Holder (Zero Recreation Inside `body`)

@MainActor
private final class GoalShelfPublisherBag: ObservableObject {
    let selectedHostId: AnyPublisher<String?, Never>
    let selectedAgentId: AnyPublisher<String?, Never>
    let goalRuns: AnyPublisher<[FfiGoalRunRecord], Never>
    let hostDetailsByHostId: AnyPublisher<[String: FfiHostDetail], Never>
    let currentHostDetail: AnyPublisher<FfiHostDetail?, Never>
    let dismissedGoalIds: AnyPublisher<[String], Never>
    let planShelfVersion: AnyPublisher<UInt64, Never>
    let totalTurnCount: AnyPublisher<UInt32, Never>
    let goalEditorRequestNonce: AnyPublisher<UInt64, Never>

    init(store: OrbitIosStore) {
        self.selectedHostId = store.$selectedHostId
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
        self.selectedAgentId = store.$selectedAgentId
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
        self.goalRuns = store.$goalRuns
            .dropFirst()
            .eraseToAnyPublisher()
        self.hostDetailsByHostId = store.$hostDetailsByHostId
            .dropFirst()
            .eraseToAnyPublisher()
        self.currentHostDetail = store.$currentHostDetail
            .dropFirst()
            .eraseToAnyPublisher()
        self.dismissedGoalIds = store.composerState.$dismissedGoalIds
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
        // Observe coarse `planShelfVersion` + `totalTurnCount` instead of 30Hz `$agentStage`.
        self.planShelfVersion = store.stageState.$planShelfVersion
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
        self.totalTurnCount = store.stageState.$totalTurnCount
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
        self.goalEditorRequestNonce = store.$goalEditorRequestNonce
            .dropFirst()
            .eraseToAnyPublisher()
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

    @StateObject private var publishers: GoalShelfPublisherBag
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        self._publishers = StateObject(wrappedValue: GoalShelfPublisherBag(store: store))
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
            ComposerGoalEditorSheet(
                objective: $editObjective,
                criteriaText: $editCriteriaText,
                verifyCommand: $editVerifyCommand,
                maxIterationsText: $editMaxIterationsText,
                isSaving: isSavingEdit,
                onCancel: cancelEditing,
                onSave: {
                    if let goal = cachedInput.goal ?? resolveCurrentSessionGoal() {
                        saveGoalEdits(goal)
                    }
                }
            )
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
                selectedHostDetail: store.selectedHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onDisappear {
            cancelAllTasks()
            pendingControlAction = nil
            isConfirmingStop = false
        }
        .onReceive(publishers.selectedHostId) { nextHostId in
            handleScopeOrGoalUpdate(
                hostId: nextHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                selectedHostDetail: store.selectedHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(publishers.selectedAgentId) { nextAgentId in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: nextAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                selectedHostDetail: store.selectedHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(publishers.goalRuns) { nextGoalRuns in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: nextGoalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                selectedHostDetail: store.selectedHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(publishers.hostDetailsByHostId) { nextDetails in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: nextDetails,
                selectedHostDetail: store.selectedHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(publishers.currentHostDetail) { _ in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                selectedHostDetail: store.selectedHostDetail,
                dismissedIds: store.composerState.dismissedGoalIds
            )
        }
        .onReceive(publishers.dismissedGoalIds) { nextDismissedIds in
            handleScopeOrGoalUpdate(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                goalRuns: store.goalRuns,
                detailsByHostId: store.hostDetailsByHostId,
                selectedHostDetail: store.selectedHostDetail,
                dismissedIds: nextDismissedIds
            )
        }
        .onReceive(publishers.planShelfVersion) { _ in
            guard shelfState.visibleGoal != nil || cachedInput.goal != nil else { return }
            handleStageUpdate(
                stage: store.stageState.agentStage,
                totalTurnCount: store.stageState.totalTurnCount
            )
        }
        .onReceive(publishers.totalTurnCount) { nextTotalCount in
            guard shelfState.visibleGoal != nil || cachedInput.goal != nil else { return }
            handleStageUpdate(
                stage: store.stageState.agentStage,
                totalTurnCount: nextTotalCount
            )
        }
        .onReceive(publishers.goalEditorRequestNonce) { _ in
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
        let criteriaCounts = OrbitIosGoalShelfModel.countCriteria(goal)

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
                    ComposerGoalShelfDetailContent(
                        goal: goal,
                        pendingControlAction: pendingControlAction,
                        onControl: { action in
                            executeGoalControl(goal: goal, action: action)
                        },
                        onRequestStop: {
                            OrbitHaptics.trigger(.warning)
                            isConfirmingStop = true
                        },
                        onEdit: {
                            beginEditing(goal)
                        }
                    )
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
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 12)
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

    // MARK: - Narrow Input Projection & Reconciliation

    private func currentNowMs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    }

    private func resolveDetailGoals(
        hostId: String?,
        detailsByHostId: [String: FfiHostDetail],
        selectedHostDetail: FfiHostDetail?
    ) -> [FfiGoalRunRecord] {
        if let hostId, !hostId.isEmpty {
            if let cached = detailsByHostId[hostId] {
                return cached.goalRuns
            }
            if selectedHostDetail?.host.hostId == hostId {
                return selectedHostDetail?.goalRuns ?? []
            }
            return []
        }
        return selectedHostDetail?.goalRuns ?? []
    }

    private func resolveCurrentSessionGoal() -> FfiGoalRunRecord? {
        guard let aid = store.selectedAgentId, !aid.isEmpty else { return nil }
        let detailGoals = resolveDetailGoals(
            hostId: store.selectedHostId,
            detailsByHostId: store.hostDetailsByHostId,
            selectedHostDetail: store.selectedHostDetail
        )
        return OrbitIosGoalShelfModel.selectSessionGoalRun(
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
        selectedHostDetail: FfiHostDetail?,
        dismissedIds: [String]
    ) {
        let nextScopeKey = "\(hostId ?? "")::\(agentId ?? "")"
        let goal: FfiGoalRunRecord? = {
            guard let aid = agentId, !aid.isEmpty else { return nil }
            let detailGoals = resolveDetailGoals(
                hostId: hostId,
                detailsByHostId: detailsByHostId,
                selectedHostDetail: selectedHostDetail
            )
            return OrbitIosGoalShelfModel.selectSessionGoalRun(
                hostDetailGoals: detailGoals,
                storeGoals: goalRuns,
                agentId: aid
            )
        }()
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
        let appended = OrbitIosGoalShelfModel.detectNewTurnAppendedForScope(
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
        let result = OrbitIosGoalShelfModel.reconcile(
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
        let remainingMs = max(0, OrbitIosGoalShelfModel.succeededAutoDismissMs - elapsed) + 25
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

            let outcome = await store.controlGoalRunScoped(
                hostId: targetHostId,
                goalId: targetGoalId,
                action: action
            )
            guard !Task.isCancelled,
                  controlGeneration == capturedGen,
                  store.selectedHostId == targetHostId,
                  store.selectedAgentId == targetAgentId else {
                return
            }

            switch outcome {
            case .success:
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
            let outcome = await store.updateGoalRunScoped(
                hostId: targetHostId,
                goalId: targetGoalId,
                objective: cleanObjective,
                criteria: cleanCriteria,
                verifyCommand: cleanVerify.isEmpty ? nil : cleanVerify,
                clearVerifyCommand: shouldClearVerify,
                maxIterations: parsedMaxIter,
                maxDurationSecs: nil
            )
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
            case .success:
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
        let counts = OrbitIosGoalShelfModel.countCriteria(goal)
        let elapsedText = OrbitIosGoalShelfModel.formatDuration(
            OrbitIosGoalShelfModel.resolveElapsedSecs(goal, nowMs: currentNowMs())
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
