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

// MARK: - Composer Goal Shelf View (H-28)

/// Compact docked shelf above `OmniComposerView` displaying active, verifying, paused, or
/// freshly-completed `/goal` runs with step/criteria progress, semantic status pill, and quick controls.
struct ComposerGoalShelfView: View {
    @ObservedObject var store: OrbitIosStore
    @ObservedObject private var stageState: OrbitStageStreamState
    @ObservedObject private var composer: OrbitComposerState

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var shelfState: OrbitGoalShelfState = .empty
    @State private var lastTailTurn: OrbitGoalTailTurnSnapshot? = nil
    @State private var clockNowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)
    @State private var autoDismissTask: Task<Void, Never>? = nil

    // Inline Edit State
    @State private var isEditing: Bool = false
    @State private var editHostId: String = ""
    @State private var editAgentId: String = ""
    @State private var editGoalId: String = ""
    @State private var editObjective: String = ""
    @State private var editCriteriaText: String = ""
    @State private var isSavingEdit: Bool = false
    @State private var editGeneration: UInt64 = 0

    init(store: OrbitIosStore) {
        self.store = store
        self._stageState = ObservedObject(wrappedValue: store.stageState)
        self._composer = ObservedObject(wrappedValue: store.composerState)
    }

    private var activeScopeKey: String {
        "\(store.selectedHostId ?? "")::\(store.selectedAgentId ?? "")"
    }

    private var activeSessionGoal: FfiGoalRunRecord? {
        guard let aid = store.selectedAgentId, !aid.isEmpty else { return nil }
        let detailGoals = store.detail(forHostId: store.selectedHostId)?.goalRuns ?? []
        return OrbitGoalShelfModel.selectSessionGoalRun(
            hostDetailGoals: detailGoals,
            storeGoals: store.goalRuns,
            agentId: aid
        )
    }

    private var isLiveClockNeeded: Bool {
        guard let status = shelfState.visibleGoal?.status else { return false }
        return status == .running || status == .verifying
    }

    private var goalSyncFingerprint: String {
        let g = activeSessionGoal
        let dismissed = composer.dismissedGoalIds.count
        let statusDesc = g.map { String(describing: $0.status) } ?? ""
        return "\(activeScopeKey)|\(g?.goalId ?? "")|\(statusDesc)|\(g?.updatedAtMs ?? 0)|\(g?.currentIteration ?? 0)|\(g?.criteria.map(\.passed).description ?? "")|\(dismissed)"
    }

    var body: some View {
        Group {
            if let goal = shelfState.visibleGoal {
                shelfCard(for: goal)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            lastTailTurn = captureTailTurnSnapshot()
            clockNowMs = currentNowMs()
            syncGoalShelf(newTurnStarted: false)
        }
        .onDisappear {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        }
        .onChange(of: activeScopeKey) { _ in
            cancelEditing()
            autoDismissTask?.cancel()
            autoDismissTask = nil
            shelfState = .empty
            lastTailTurn = captureTailTurnSnapshot()
            syncGoalShelf(newTurnStarted: false)
        }
        .onChange(of: goalSyncFingerprint) { _ in
            syncGoalShelf(newTurnStarted: false)
        }
        .onChange(of: stageState.agentStage?.revision ?? 0) { _ in
            let nextSnap = captureTailTurnSnapshot()
            let appended = OrbitGoalShelfModel.detectNewTurnAppendedForScope(
                prev: lastTailTurn,
                scopeKey: nextSnap.scopeKey,
                tailTurnKey: nextSnap.tailTurnKey,
                totalTurnCount: nextSnap.totalTurnCount
            )
            lastTailTurn = nextSnap
            if appended {
                syncGoalShelf(newTurnStarted: true)
            }
        }
        .task(id: isLiveClockNeeded ? (shelfState.visibleGoal?.goalId ?? "") : "") {
            guard isLiveClockNeeded else { return }
            while !Task.isCancelled {
                clockNowMs = currentNowMs()
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    break
                }
            }
        }
    }

    // MARK: - Shelf Card UI

    private func shelfCard(for goal: FfiGoalRunRecord) -> some View {
        let criteriaCounts = OrbitGoalShelfModel.countCriteria(goal)
        let elapsedText = OrbitGoalShelfModel.formatDuration(
            OrbitGoalShelfModel.resolveElapsedSecs(goal, nowMs: clockNowMs)
        )

        return VStack(alignment: .leading, spacing: 0) {
            // Compact single-line header row
            HStack(spacing: OrbitSpacing.xs + 2) {
                Button {
                    toggleExpanded()
                } label: {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        statusLeadingGlyph(for: goal.status)

                        statusPill(for: goal.status)

                        Text(goal.objective)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        if criteriaCounts.total > 0 {
                            Text("\(criteriaCounts.passed)/\(criteriaCounts.total)")
                                .font(OrbitTypography.code(.medium))
                                .foregroundStyle(palette.fgMuted)
                                .fixedSize()
                        } else if goal.maxIterations > 0 {
                            Text("#\(goal.currentIteration)/\(goal.maxIterations)")
                                .font(OrbitTypography.code(.medium))
                                .foregroundStyle(palette.fgMuted)
                                .fixedSize()
                        }

                        Text(elapsedText)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .fixedSize()

                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .rotationEffect(.degrees(shelfState.expanded ? 180 : 0))
                            .animation(reduceMotion ? nil : OrbitMotion.ui, value: shelfState.expanded)
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.xs)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(goalHeaderAccessibilityLabel(goal: goal, elapsedText: elapsedText))

                Button {
                    dismissCurrentGoal()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Dismiss goal shelf"))
            }

            if shelfState.expanded {
                OrbitHairline()
                expandedGoalBody(for: goal)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.75)
        )
        .shadow(
            color: palette.isDark
                ? Color.black.opacity(0.18)
                : Color(hex: "#14161D").opacity(0.043),
            radius: 8,
            y: 2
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
            bg = palette.direct.opacity(0.14)
        case .paused:
            fg = palette.warning
            bg = palette.warning.opacity(0.14)
        case .verifying:
            fg = palette.accentSky
            bg = palette.accentSky.opacity(0.14)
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

    @ViewBuilder
    private func expandedGoalBody(for goal: FfiGoalRunRecord) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            if isEditingCurrentGoal(goal) {
                goalEditorSection(for: goal)
            } else {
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
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(goal.criteria, id: \.id) { criterion in
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: criterion.passed ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(criterion.passed ? palette.direct : palette.fgMuted)
                                    .padding(.top, 1.5)

                                Text(criterion.label)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(criterion.passed ? palette.fgMuted : palette.fgPrimary)
                                    .strikethrough(criterion.passed)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }

                if goal.status != .succeeded {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        if goal.status == .paused {
                            Button {
                                store.controlGoal(goalId: goal.goalId, action: .resume)
                            } label: {
                                Text(OrbitL10n.tr("Resume"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.onPrimary)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .frame(height: 30)
                                    .background(palette.primary, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                store.controlGoal(goalId: goal.goalId, action: .pause)
                            } label: {
                                Text(OrbitL10n.tr("Pause"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .frame(height: 30)
                                    .background(palette.subtleFill, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            store.controlGoal(goalId: goal.goalId, action: .cancel)
                        } label: {
                            Text(OrbitL10n.tr("Stop"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.danger)
                                .padding(.horizontal, OrbitSpacing.md)
                                .frame(height: 30)
                                .background(palette.danger.opacity(0.13), in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            beginEditing(goal)
                        } label: {
                            Text(OrbitL10n.tr("Edit"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .frame(height: 30)
                                .background(palette.subtleFill, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 4)

                        Text("#\(goal.currentIteration)/\(goal.maxIterations)")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .fixedSize()
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.sm + 2)
    }

    private func goalEditorSection(for goal: FfiGoalRunRecord) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.tr("Objective"))
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("Goal objective"), text: $editObjective)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, OrbitSpacing.sm + 2)
                .frame(height: 34)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.75)
                )

            Text(OrbitL10n.tr("Criteria (one per line)"))
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .padding(.top, 2)

            TextField(OrbitL10n.tr("Acceptance criteria…"), text: $editCriteriaText, axis: .vertical)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(2...5)
                .padding(.horizontal, OrbitSpacing.sm + 2)
                .padding(.vertical, 7)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.75)
                )

            HStack(spacing: OrbitSpacing.xs + 2) {
                Spacer(minLength: 0)

                Button {
                    cancelEditing()
                } label: {
                    Text(OrbitL10n.tr("Cancel"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 30)
                        .background(palette.subtleFill, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    saveGoalEdits(goal)
                } label: {
                    Text(isSavingEdit ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 30)
                        .background(palette.primary, in: Capsule())
                        .opacity(isSavingEdit || editObjective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSavingEdit || editObjective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 2)
        }
    }

    // MARK: - Actions & Reconciliation

    private func currentNowMs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    }

    private func captureTailTurnSnapshot() -> OrbitGoalTailTurnSnapshot {
        let turns = stageState.agentStage?.turns ?? []
        let tailKey = turns.last?.key ?? ""
        return OrbitGoalTailTurnSnapshot(
            scopeKey: activeScopeKey,
            tailTurnKey: tailKey,
            totalTurnCount: turns.count
        )
    }

    private func syncGoalShelf(newTurnStarted: Bool) {
        let goal = activeSessionGoal
        if isEditing && (
            goal == nil
                || goal?.goalId != editGoalId
                || store.selectedHostId != editHostId
                || store.selectedAgentId != editAgentId
        ) {
            cancelEditing()
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let dismissedSet = Set(composer.dismissedGoalIds)
        let result = OrbitGoalShelfModel.reconcile(
            prev: shelfState,
            goal: goal,
            nowMs: nowMs,
            dismissedGoalIds: dismissedSet,
            newTurnStarted: newTurnStarted
        )
        shelfState = result.state
        if let autoDismissId = result.autoDismissGoalId {
            composer.dismissGoalInShelf(autoDismissId)
        }
        scheduleAutoDismissIfNeeded(nowMs: nowMs)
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
            syncGoalShelf(newTurnStarted: false)
        }
    }

    private func toggleExpanded() {
        let nextExpanded = !shelfState.expanded
        store.hapticLight()
        if reduceMotion {
            shelfState.expanded = nextExpanded
            if !nextExpanded { cancelEditing() }
        } else {
            withAnimation(OrbitMotion.ui) {
                shelfState.expanded = nextExpanded
                if !nextExpanded { cancelEditing() }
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
        cancelEditing()
        composer.dismissGoalInShelf(goal.goalId)
        shelfState = .empty
        store.hapticLight()
    }

    private func beginEditing(_ goal: FfiGoalRunRecord) {
        editGeneration &+= 1
        editHostId = store.selectedHostId ?? ""
        editAgentId = store.selectedAgentId ?? ""
        editGoalId = goal.goalId
        editObjective = goal.objective
        editCriteriaText = goal.criteria.map(\.label).joined(separator: "\n")
        isEditing = true
        isSavingEdit = false
        store.hapticLight()
    }

    private func cancelEditing() {
        editGeneration &+= 1
        isEditing = false
        isSavingEdit = false
        editHostId = ""
        editAgentId = ""
        editGoalId = ""
        editObjective = ""
        editCriteriaText = ""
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

        isSavingEdit = true
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: targetHostId) { core, hid in
                try core.updateGoalRun(
                    hostId: hid,
                    goalId: targetGoalId,
                    objective: cleanObjective,
                    criteria: cleanCriteria,
                    verifyCommand: nil,
                    clearVerifyCommand: false,
                    maxIterations: nil,
                    maxDurationSecs: nil
                )
            }
            guard gen == editGeneration,
                  store.selectedHostId == targetHostId,
                  store.selectedAgentId == targetAgentId else {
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
                store.hapticSuccess()
                store.showToast(OrbitL10n.tr("Goal updated"))
                cancelEditing()
            case .stale:
                cancelEditing()
            case let .failure(msg):
                store.hapticWarning()
                store.showToast(msg, isWarning: true)
            }
        }
    }

    private func goalHeaderAccessibilityLabel(goal: FfiGoalRunRecord, elapsedText: String) -> String {
        let status = statusLabel(for: goal.status)
        let counts = OrbitGoalShelfModel.countCriteria(goal)
        if counts.total > 0 {
            return "\(status): \(goal.objective), \(counts.passed) of \(counts.total), \(elapsedText)"
        }
        return "\(status): \(goal.objective), \(elapsedText)"
    }
}
