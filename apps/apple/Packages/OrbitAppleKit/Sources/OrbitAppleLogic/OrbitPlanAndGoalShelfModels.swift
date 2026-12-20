import Foundation

// MARK: - Plan Shelf Model (`apps/desktop/src/components/composer/composer-plan-shelf-model.ts`)

public enum OrbitPlanActivityMode: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case foreground
    case backgroundActive = "background_active"
    case timerWaiting = "timer_waiting"
    case awaitingDecision = "awaiting_decision"
    case stopped
}

public struct OrbitPlanActivityInput: Equatable, Hashable, Sendable {
    public let isForegroundRunning: Bool
    public let hasPendingDecisions: Bool
    public let isAwaitingPermission: Bool
    public let hasBackgroundTasks: Bool
    public let hasRunningSubagents: Bool
    public let hasArmedTimers: Bool
    public let activeSubagentsCount: Int
    public let runningBackgroundTasksCount: Int
    public let armedTimersCount: Int
    public let hasActiveGoal: Bool

    public init(
        isForegroundRunning: Bool,
        hasPendingDecisions: Bool = false,
        isAwaitingPermission: Bool = false,
        hasBackgroundTasks: Bool = false,
        hasRunningSubagents: Bool = false,
        hasArmedTimers: Bool = false,
        activeSubagentsCount: Int = 0,
        runningBackgroundTasksCount: Int = 0,
        armedTimersCount: Int = 0,
        hasActiveGoal: Bool = false
    ) {
        self.isForegroundRunning = isForegroundRunning
        self.hasPendingDecisions = hasPendingDecisions
        self.isAwaitingPermission = isAwaitingPermission
        self.hasBackgroundTasks = hasBackgroundTasks
        self.hasRunningSubagents = hasRunningSubagents
        self.hasArmedTimers = hasArmedTimers
        self.activeSubagentsCount = activeSubagentsCount
        self.runningBackgroundTasksCount = runningBackgroundTasksCount
        self.armedTimersCount = armedTimersCount
        self.hasActiveGoal = hasActiveGoal
    }
}

public enum OrbitPlanRowState: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case pending
    case running
    case waiting
    case completed
    case skipped
    case failed
}

public enum OrbitPlanInputStepStatus: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case pending
    case inProgress = "in_progress"
    case completed
    case skipped
    case failed
}

public struct OrbitPlanStepItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let status: OrbitPlanInputStepStatus
    public let activeForm: String?
    public let updatedSeq: Int64

    public init(
        id: String,
        title: String,
        status: OrbitPlanInputStepStatus,
        activeForm: String? = nil,
        updatedSeq: Int64
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.activeForm = activeForm
        self.updatedSeq = updatedSeq
    }
}

public struct OrbitPlanPresentedRow: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let state: OrbitPlanRowState
    public let title: String

    public init(id: String, state: OrbitPlanRowState, title: String) {
        self.id = id
        self.state = state
        self.title = title
    }
}

public struct OrbitPlanDescription: Equatable, Hashable, Sendable {
    public let rows: [OrbitPlanPresentedRow]
    public let skipped: Int
    public let done: Int
    public let allSettled: Bool
    public let headline: OrbitPlanPresentedRow?
    public let hasFailure: Bool
    public let isFromPreviousTurn: Bool
    public let activityMode: OrbitPlanActivityMode
    public let canDismiss: Bool
    public let signature: String
    public let version: String
    public let firstSeq: Int64
    public let latestSeq: Int64
    public let wholeSnapshot: Bool

    public init(
        rows: [OrbitPlanPresentedRow],
        skipped: Int,
        done: Int,
        allSettled: Bool,
        headline: OrbitPlanPresentedRow?,
        hasFailure: Bool,
        isFromPreviousTurn: Bool,
        activityMode: OrbitPlanActivityMode,
        canDismiss: Bool,
        signature: String,
        version: String,
        firstSeq: Int64,
        latestSeq: Int64,
        wholeSnapshot: Bool
    ) {
        self.rows = rows
        self.skipped = skipped
        self.done = done
        self.allSettled = allSettled
        self.headline = headline
        self.hasFailure = hasFailure
        self.isFromPreviousTurn = isFromPreviousTurn
        self.activityMode = activityMode
        self.canDismiss = canDismiss
        self.signature = signature
        self.version = version
        self.firstSeq = firstSeq
        self.latestSeq = latestSeq
        self.wholeSnapshot = wholeSnapshot
    }
}

public struct OrbitPlanShelfPreference: Codable, Equatable, Hashable, Sendable {
    public let signature: String
    public let version: String
    public let firstSeq: Int64
    public let latestSeq: Int64
    public let sourceTurn: Int64?
    public var open: Bool
    public var autoCollapsed: Bool
    public var dismissed: Bool

    public init(
        signature: String,
        version: String,
        firstSeq: Int64,
        latestSeq: Int64,
        sourceTurn: Int64?,
        open: Bool,
        autoCollapsed: Bool,
        dismissed: Bool
    ) {
        self.signature = signature
        self.version = version
        self.firstSeq = firstSeq
        self.latestSeq = latestSeq
        self.sourceTurn = sourceTurn
        self.open = open
        self.autoCollapsed = autoCollapsed
        self.dismissed = dismissed
    }
}

/// Bounded 128-scope LRU cache preserving Plan Shelf open/dismissed preferences per session.
public struct OrbitPlanShelfCache: Equatable, Sendable {
    public static let defaultLimit = 128

    public let limit: Int
    private var order: [String] = []
    private var entries: [String: OrbitPlanShelfPreference] = [:]

    public init(limit: Int = OrbitPlanShelfCache.defaultLimit) {
        self.limit = max(1, limit)
    }

    public var count: Int { entries.count }

    public func get(scope: String) -> OrbitPlanShelfPreference? {
        entries[scope]
    }

    public mutating func save(scope: String, preference: OrbitPlanShelfPreference?) {
        if let idx = order.firstIndex(of: scope) {
            order.remove(at: idx)
        }
        if let preference {
            entries[scope] = preference
            order.append(scope)
            while order.count > limit {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        } else {
            entries.removeValue(forKey: scope)
        }
    }

    public mutating func clear() {
        order.removeAll()
        entries.removeAll()
    }
}

public enum OrbitPlanShelfModel {
    public static func resolveActivityMode(_ input: OrbitPlanActivityInput) -> OrbitPlanActivityMode {
        if input.isForegroundRunning { return .foreground }
        if input.hasPendingDecisions || input.isAwaitingPermission { return .awaitingDecision }
        if input.hasBackgroundTasks
            || input.hasRunningSubagents
            || input.activeSubagentsCount > 0
            || input.runningBackgroundTasksCount > 0
            || input.hasActiveGoal
        {
            return .backgroundActive
        }
        if input.hasArmedTimers || input.armedTimersCount > 0 {
            return .timerWaiting
        }
        return .stopped
    }

    public static func presentPlanStep(
        _ step: OrbitPlanStepItem,
        activityMode: OrbitPlanActivityMode,
        isFromPreviousTurn: Bool = false
    ) -> OrbitPlanPresentedRow {
        let state: OrbitPlanRowState
        switch step.status {
        case .inProgress:
            if (activityMode == .foreground || activityMode == .backgroundActive) && !isFromPreviousTurn {
                state = .running
            } else if activityMode == .awaitingDecision && !isFromPreviousTurn {
                state = .waiting
            } else {
                state = .pending
            }
        case .pending:
            state = .pending
        case .completed:
            state = .completed
        case .skipped:
            state = .skipped
        case .failed:
            state = .failed
        }

        let effectiveTitle: String
        if state == .running, let activeForm = step.activeForm, !activeForm.isEmpty {
            effectiveTitle = activeForm
        } else {
            effectiveTitle = step.title
        }
        return OrbitPlanPresentedRow(id: step.id, state: state, title: effectiveTitle)
    }

    public static func describePlan(
        steps: [OrbitPlanStepItem],
        activityMode: OrbitPlanActivityMode,
        latestTurnAnchorSeq: Int64? = nil
    ) -> OrbitPlanDescription? {
        guard let first = steps.first else { return nil }
        var latestSeq = first.updatedSeq
        for step in steps.dropFirst() {
            if step.updatedSeq > latestSeq {
                latestSeq = step.updatedSeq
            }
        }

        let isFromPreviousTurn: Bool
        if let latestTurnAnchorSeq {
            isFromPreviousTurn = latestTurnAnchorSeq == 0
                ? latestSeq > 0
                : latestSeq < latestTurnAnchorSeq
        } else {
            isFromPreviousTurn = false
        }

        let rows = steps.map { presentPlanStep($0, activityMode: activityMode, isFromPreviousTurn: isFromPreviousTurn) }
        let skipped = rows.filter { $0.state == .skipped }.count
        let done = skipped + rows.filter { $0.state == .completed }.count
        let failed = rows.first { $0.state == .failed }
        let inProgressCarryRow = steps.firstIndex(where: { $0.status == .inProgress }).map { rows[$0] }
        let headline =
            rows.first(where: { $0.state == .running })
            ?? rows.first(where: { $0.state == .waiting })
            ?? failed
            ?? inProgressCarryRow
            ?? rows.first(where: { $0.state == .pending })

        let allSettled = done == rows.count
        let blocksDismiss = !isFromPreviousTurn && !allSettled && activityMode != .stopped

        var signature = ""
        var version = ""
        signature.reserveCapacity(steps.count * 32)
        version.reserveCapacity(steps.count * 48)
        for step in steps {
            appendLengthPrefixed(step.id, to: &signature)
            appendLengthPrefixed(step.title, to: &signature)

            appendLengthPrefixed(step.id, to: &version)
            appendLengthPrefixed(step.title, to: &version)
            appendLengthPrefixed(step.status.rawValue, to: &version)
            appendOptionalLengthPrefixed(step.activeForm, to: &version)
        }
        let wholeSnapshot = steps.allSatisfy { $0.updatedSeq == first.updatedSeq }

        return OrbitPlanDescription(
            rows: rows,
            skipped: skipped,
            done: done,
            allSettled: allSettled,
            headline: headline,
            hasFailure: failed != nil,
            isFromPreviousTurn: isFromPreviousTurn,
            activityMode: activityMode,
            canDismiss: !blocksDismiss,
            signature: signature,
            version: version,
            firstSeq: first.updatedSeq,
            latestSeq: latestSeq,
            wholeSnapshot: wholeSnapshot
        )
    }

    public static func reconcile(
        previous: OrbitPlanShelfPreference?,
        plan: OrbitPlanDescription?,
        sourceTurn: Int64?
    ) -> OrbitPlanShelfPreference? {
        guard let plan else { return nil }
        let shouldAutoCollapse = plan.allSettled || plan.activityMode == .stopped

        let replaced: Bool
        if let previous {
            replaced =
                previous.signature != plan.signature
                || (plan.wholeSnapshot
                    && plan.firstSeq != previous.firstSeq
                    && ((sourceTurn != nil && sourceTurn != previous.sourceTurn)
                        || (previous.dismissed && plan.latestSeq > previous.latestSeq)))
        } else {
            replaced = true
        }

        if replaced {
            let startHidden = plan.isFromPreviousTurn || (previous == nil && plan.activityMode == .stopped)
            return OrbitPlanShelfPreference(
                signature: plan.signature,
                version: plan.version,
                firstSeq: plan.firstSeq,
                latestSeq: plan.latestSeq,
                sourceTurn: sourceTurn,
                open: !shouldAutoCollapse,
                autoCollapsed: shouldAutoCollapse,
                dismissed: startHidden
            )
        }

        guard let previous else { return nil }
        var open = previous.open
        var autoCollapsed = previous.autoCollapsed
        if shouldAutoCollapse && !previous.autoCollapsed {
            if previous.open {
                open = false
                autoCollapsed = true
            }
        } else if !shouldAutoCollapse && previous.autoCollapsed {
            open = true
            autoCollapsed = false
        }

        let retiredByNextTurn = plan.isFromPreviousTurn
        let keepDismissed =
            previous.dismissed
            && previous.version == plan.version
            && previous.latestSeq == plan.latestSeq
            && (plan.canDismiss || plan.allSettled)
        let dismissed = retiredByNextTurn || keepDismissed
        let knownTurn = sourceTurn ?? previous.sourceTurn

        return OrbitPlanShelfPreference(
            signature: plan.signature,
            version: plan.version,
            firstSeq: plan.firstSeq,
            latestSeq: plan.latestSeq,
            sourceTurn: knownTurn,
            open: open,
            autoCollapsed: autoCollapsed,
            dismissed: dismissed
        )
    }

    /// Toggles manual Plan Shelf expansion without losing the `autoCollapsed` latch on
    /// settled or stopped plans (otherwise the immediate `reconcile` pass re-collapses it).
    public static func toggledOpen(
        preference: OrbitPlanShelfPreference,
        plan: OrbitPlanDescription
    ) -> OrbitPlanShelfPreference {
        var next = preference
        next.open.toggle()
        if next.open && (plan.allSettled || plan.activityMode == .stopped) {
            next.autoCollapsed = true
        }
        return next
    }

    private static func appendLengthPrefixed(_ field: String, to buffer: inout String) {
        buffer.append(String(field.utf8.count))
        buffer.append(":")
        buffer.append(field)
        buffer.append(";")
    }

    private static func appendOptionalLengthPrefixed(_ field: String?, to buffer: inout String) {
        guard let field else {
            buffer.append("-;")
            return
        }
        appendLengthPrefixed(field, to: &buffer)
    }
}

// MARK: - Goal Shelf Model (`apps/desktop/src/components/composer/composer-goal-shelf-model.ts`)

public enum OrbitGoalRunStatus: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case running
    case verifying
    case paused
    case succeeded
    case failed
    case canceled

    public var isActiveOrPaused: Bool {
        self == .running || self == .verifying || self == .paused
    }
}

public struct OrbitGoalShelfRecord: Equatable, Hashable, Sendable {
    public let goalId: String
    public let status: OrbitGoalRunStatus
    public let startedAtMs: Int64
    public let updatedAtMs: Int64
    public let finishedAtMs: Int64?
    public let activeDurationSecs: Int64?

    public init(
        goalId: String,
        status: OrbitGoalRunStatus,
        startedAtMs: Int64,
        updatedAtMs: Int64,
        finishedAtMs: Int64? = nil,
        activeDurationSecs: Int64? = nil
    ) {
        self.goalId = goalId
        self.status = status
        self.startedAtMs = startedAtMs
        self.updatedAtMs = updatedAtMs
        self.finishedAtMs = finishedAtMs
        self.activeDurationSecs = activeDurationSecs
    }
}

public struct OrbitGoalShelfPreference: Codable, Equatable, Hashable, Sendable {
    public let goalId: String
    public var open: Bool
    public var dismissed: Bool
    public var observedActive: Bool
    public var settledLive: Bool
    public var settledTurnAnchorSeq: Int64?

    public init(
        goalId: String,
        open: Bool,
        dismissed: Bool,
        observedActive: Bool,
        settledLive: Bool,
        settledTurnAnchorSeq: Int64?
    ) {
        self.goalId = goalId
        self.open = open
        self.dismissed = dismissed
        self.observedActive = observedActive
        self.settledLive = settledLive
        self.settledTurnAnchorSeq = settledTurnAnchorSeq
    }
}

/// Bounded 64-entry store for synced `dismissedGoalIds` (FIFO eviction matching Desktop).
public struct OrbitDismissedGoalStore: Equatable, Sendable {
    public static let storageKey = "orbit.dismissedGoalIds.v1"
    public static let maxDismissedGoalIds = 64

    public let maxEntries: Int
    private var ordered: [String] = []
    private var lookup: Set<String> = []

    public init(initialIds: [String] = [], maxEntries: Int = OrbitDismissedGoalStore.maxDismissedGoalIds) {
        self.maxEntries = max(1, maxEntries)
        mergeSynced(initialIds)
    }

    public func contains(_ goalId: String) -> Bool {
        lookup.contains(goalId)
    }

    public var ids: [String] { ordered }

    @discardableResult
    public mutating func add(_ goalId: String) -> Bool {
        let trimmed = goalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !lookup.contains(trimmed) else { return false }
        ordered.append(trimmed)
        lookup.insert(trimmed)
        while ordered.count > maxEntries {
            let oldest = ordered.removeFirst()
            lookup.remove(oldest)
        }
        return true
    }

    public mutating func mergeSynced(_ ids: [String]) {
        for id in ids {
            _ = add(id)
        }
    }

    public func encodeJSON() throws -> String {
        let data = try JSONEncoder().encode(ordered)
        return String(decoding: data, as: UTF8.self)
    }

    public static func decodeJSON(_ json: String, maxEntries: Int = maxDismissedGoalIds) -> OrbitDismissedGoalStore {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else {
            return OrbitDismissedGoalStore(maxEntries: maxEntries)
        }
        return OrbitDismissedGoalStore(initialIds: decoded, maxEntries: maxEntries)
    }
}

public struct OrbitGoalShelfCache: Equatable, Sendable {
    public static let defaultLimit = 64

    public let limit: Int
    private var order: [String] = []
    private var entries: [String: OrbitGoalShelfPreference] = [:]

    public init(limit: Int = OrbitGoalShelfCache.defaultLimit) {
        self.limit = max(1, limit)
    }

    public var count: Int { entries.count }

    public func get(scope: String) -> OrbitGoalShelfPreference? {
        entries[scope]
    }

    public mutating func save(scope: String, preference: OrbitGoalShelfPreference?) {
        if let idx = order.firstIndex(of: scope) {
            order.remove(at: idx)
        }
        if let preference {
            entries[scope] = preference
            order.append(scope)
            while order.count > limit {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        } else {
            entries.removeValue(forKey: scope)
        }
    }
}

public enum OrbitGoalShelfModel {
    /// 4s completion dwell before a live-achieved goal banner auto-dismisses when unhovered & collapsed.
    public static let succeededAutoDismissMs: Int64 = 4_000
    /// 10s grace window so a goal that finished right before switching into a thread still confirms once.
    public static let succeededFreshHandoffMs: Int64 = 10_000
    public static let succeededRecentWindowMs: Int64 = 120_000

    public static func reconcile(
        previous: OrbitGoalShelfPreference?,
        goal: OrbitGoalShelfRecord?,
        latestTurnAnchorSeq: Int64?,
        isDismissed: (String) -> Bool,
        nowMs: Int64
    ) -> OrbitGoalShelfPreference? {
        guard let goal else { return nil }
        let sameGoal = previous?.goalId == goal.goalId

        if goal.status.isActiveOrPaused {
            let nextOpen = sameGoal ? (previous?.open ?? false) : false
            return OrbitGoalShelfPreference(
                goalId: goal.goalId,
                open: nextOpen,
                dismissed: false,
                observedActive: true,
                settledLive: false,
                settledTurnAnchorSeq: nil
            )
        }

        if goal.status == .succeeded || goal.status == .failed || goal.status == .canceled {
            if isDismissed(goal.goalId) || (sameGoal && previous?.dismissed == true) {
                return OrbitGoalShelfPreference(
                    goalId: goal.goalId,
                    open: false,
                    dismissed: true,
                    observedActive: sameGoal ? (previous?.observedActive ?? false) : false,
                    settledLive: false,
                    settledTurnAnchorSeq: sameGoal ? previous?.settledTurnAnchorSeq : nil
                )
            }

            let isSucceeded = (goal.status == .succeeded)
            let wasObservedActive = sameGoal && (previous?.observedActive == true)
            let wasSettledLive = sameGoal && (previous?.settledLive == true)
            let hasSettledState = wasSettledLive || (sameGoal && previous?.settledTurnAnchorSeq != nil)
            let finishedAt = goal.finishedAtMs ?? goal.updatedAtMs
            let isFreshHandoff = !sameGoal && (nowMs - finishedAt) <= succeededFreshHandoffMs

            if isSucceeded && !wasObservedActive && !wasSettledLive && !isFreshHandoff {
                return OrbitGoalShelfPreference(
                    goalId: goal.goalId,
                    open: false,
                    dismissed: true,
                    observedActive: false,
                    settledLive: false,
                    settledTurnAnchorSeq: nil
                )
            }

            var settledAnchor = hasSettledState ? previous?.settledTurnAnchorSeq : latestTurnAnchorSeq
            if (settledAnchor == nil || settledAnchor == 0),
               let anchor = latestTurnAnchorSeq,
               anchor > 0
            {
                settledAnchor = anchor
            }

            let hadConfirmedSettledAnchor = sameGoal && ((previous?.settledTurnAnchorSeq ?? 0) > 0)
            let startedNewTurnAfterSettlement: Bool
            if hadConfirmedSettledAnchor,
               let settled = settledAnchor,
               settled > 0,
               let current = latestTurnAnchorSeq
            {
                startedNewTurnAfterSettlement = current == 0 || current > settled
            } else {
                startedNewTurnAfterSettlement = false
            }

            if startedNewTurnAfterSettlement {
                return OrbitGoalShelfPreference(
                    goalId: goal.goalId,
                    open: false,
                    dismissed: true,
                    observedActive: wasObservedActive || !isSucceeded,
                    settledLive: false,
                    settledTurnAnchorSeq: settledAnchor
                )
            }

            let nextOpen = sameGoal ? (previous?.open ?? false) : false
            return OrbitGoalShelfPreference(
                goalId: goal.goalId,
                open: nextOpen,
                dismissed: false,
                observedActive: wasObservedActive || isSucceeded,
                settledLive: isSucceeded,
                settledTurnAnchorSeq: settledAnchor
            )
        }

        return nil
    }

    /// Hover-safe 4-second auto-dismiss eligibility for a live-settled succeeded goal banner.
    public static func shouldScheduleAutoDismiss(
        preference: OrbitGoalShelfPreference?,
        isHovered: Bool
    ) -> Bool {
        guard let pref = preference else { return false }
        return pref.settledLive && !pref.dismissed && !pref.open && !isHovered
    }

    public static func formatGoalDuration(totalSeconds: Int64) -> String {
        let secs = max(0, totalSeconds)
        if secs < 60 { return "\(secs)s" }
        let mins = secs / 60
        let remSecs = secs % 60
        if mins < 60 {
            return remSecs == 0 ? "\(mins)m" : "\(mins)m \(remSecs)s"
        }
        let hours = mins / 60
        let remMins = mins % 60
        if hours < 24 {
            return remMins == 0 ? "\(hours)h" : "\(hours)h \(remMins)m"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours == 0 ? "\(days)d" : "\(days)d \(remHours)h"
    }

    public static func computeGoalElapsedSecs(_ goal: OrbitGoalShelfRecord, nowMs: Int64) -> Int64 {
        let recorded = goal.activeDurationSecs ?? 0
        if goal.status == .running || goal.status == .verifying {
            if recorded > 0 {
                let delta = max(0, (nowMs - goal.updatedAtMs) / 1_000)
                return recorded + delta
            }
            let anchor = goal.updatedAtMs > goal.startedAtMs ? goal.startedAtMs : goal.updatedAtMs
            return max(0, (nowMs - anchor) / 1_000)
        }
        if recorded > 0 { return recorded }
        let endMs = goal.finishedAtMs ?? goal.updatedAtMs
        return max(0, (endMs - goal.startedAtMs) / 1_000)
    }
}
