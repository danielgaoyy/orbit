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
struct GoalElapsedText: View {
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

struct GoalShelfPressStyle: ButtonStyle {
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
