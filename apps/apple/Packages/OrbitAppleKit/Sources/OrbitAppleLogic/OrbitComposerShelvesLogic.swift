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

// MARK: - Slash Commands, Enter Action & 14+1 Contextual Placeholders (`slash-commands.ts`, `slash-command-icon.ts`, `omni-composer.tsx`)

public enum OrbitComposerInlineDirective: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case btw
    case goal
    case plan
    case review
    case compact
    case orbit
    case orbitHandoff = "orbit-handoff"
    case orbitCommittee = "orbit-committee"
    case orbitAdvisor = "orbit-advisor"
}

public enum OrbitSlashCommandGroupId: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case workflows
    case session
    case tools
    case orchestration
    case commands
    case skills
}

public struct OrbitSlashCommandItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let command: String
    public let label: String
    public let description: String
    public let iconKey: String
    public let keywords: [String]

    public init(
        id: String,
        command: String,
        label: String,
        description: String,
        iconKey: String = "",
        keywords: [String] = []
    ) {
        self.id = id
        self.command = command
        self.label = label
        self.description = description
        self.iconKey = iconKey
        self.keywords = keywords
    }
}

public enum OrbitComposerSubmissionResolution: Equatable, Hashable, Sendable {
    case btw(text: String)
    case goalInspect
    case goalClear
    case goalEdit
    case prompt(directive: OrbitComposerInlineDirective?)
}

public enum OrbitActiveTurnSendBehavior: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case queue
    case steer
}

public struct OrbitComposerEnterAction: Equatable, Hashable, Sendable {
    public let submit: Bool
    public let steerImmediately: Bool

    public init(submit: Bool, steerImmediately: Bool) {
        self.submit = submit
        self.steerImmediately = steerImmediately
    }
}

public enum OrbitComposerPlaceholderState: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case defaultPrompt = "composer.placeholder"
    case followUp = "composer.placeholderFollowUp"
    case running = "composer.placeholderRunning"
    case runningSteer = "composer.placeholderRunningSteer"
    case awaitingApproval = "composer.placeholderAwaitingApproval"
    case personalAgent = "personalAgent.placeholder"
    case btw = "composer.placeholderBtw"
    case goal = "composer.placeholderGoal"
    case plan = "composer.placeholderPlan"
    case review = "composer.placeholderReview"
    case compact = "composer.placeholderCompact"
    case orbit = "composer.placeholderOrbit"
    case orbitHandoff = "composer.placeholderOrbitHandoff"
    case orbitCommittee = "composer.placeholderOrbitCommittee"
    case orbitAdvisor = "composer.placeholderOrbitAdvisor"

    public var requiresAlternateSendShortcut: Bool {
        self == .running || self == .runningSteer
    }
}

public struct OrbitComposerTurnPresentation: Equatable, Hashable, Sendable {
    public let isTurnBusy: Bool
    public let steerOnPrimarySubmit: Bool
    public let tooltipKey: String
    public let placeholderState: OrbitComposerPlaceholderState

    public init(
        isTurnBusy: Bool,
        steerOnPrimarySubmit: Bool,
        tooltipKey: String,
        placeholderState: OrbitComposerPlaceholderState
    ) {
        self.isTurnBusy = isTurnBusy
        self.steerOnPrimarySubmit = steerOnPrimarySubmit
        self.tooltipKey = tooltipKey
        self.placeholderState = placeholderState
    }
}

public enum OrbitSlashCommandLogic {
    public static let groupOrder: [OrbitSlashCommandGroupId] = [
        .workflows,
        .session,
        .tools,
        .orchestration,
        .commands,
        .skills,
    ]

    public static let sessionRequiredIds: Set<String> = ["fork", "compact", "export", "copy"]

    private static let goalClearArgs: Set<String> = ["clear", "stop", "off", "cancel", "reset", "none"]
    private static let rawPrefixRegex = try? NSRegularExpression(
        pattern: #"^\s*/(btw|goal)(?=\s|$)"#,
        options: [.caseInsensitive]
    )

    public static func normalizeDirectiveLabel(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix("/") {
            result.removeFirst()
        }
        return result
    }

    public static func resolveGroup(_ cmd: OrbitSlashCommandItem) -> OrbitSlashCommandGroupId {
        if cmd.iconKey == "command" || cmd.id.hasPrefix("cmd:") { return .commands }
        if cmd.iconKey == "skill" || cmd.id.hasPrefix("skill:") { return .skills }
        switch cmd.id {
        case "plan", "review", "compact", "goal", "btw", "fork":
            return .workflows
        case "supervised", "auto", "edits", "full", "fast", "new":
            return .session
        case "orbit", "orbit-handoff", "orbit-committee", "orbit-advisor":
            return .orchestration
        case "diff", "files", "terminal", "browser", "export", "copy", "settings":
            return .tools
        default:
            return .tools
        }
    }

    public static func isSessionRequired(_ cmd: OrbitSlashCommandItem) -> Bool {
        sessionRequiredIds.contains(cmd.id)
    }

    /// Semantic Apple SF Symbol mapping aligned 1:1 with `slash-command-icon.ts` (23+ built-ins + cmd/skill).
    public static func sfSymbolName(id: String, iconKey: String = "") -> String {
        if iconKey == "command" || id.hasPrefix("cmd:") {
            return "terminal"
        }
        if iconKey == "skill" || id.hasPrefix("skill:") {
            return "sparkles"
        }
        let key = id.isEmpty ? iconKey : id
        switch key {
        case "fork": return "tuningfork"
        case "btw": return "bubble.left.and.exclamationmark.bubble.right"
        case "plan": return "checklist"
        case "goal": return "target"
        case "review": return "doc.text.magnifyingglass"
        case "diff": return "arrow.left.arrow.right.square"
        case "files": return "folder"
        case "browser": return "globe"
        case "compact": return "arrow.down.and.line.horizontal.and.arrow.up"
        case "export": return "square.and.arrow.down"
        case "copy": return "doc.on.doc"
        case "fast", "zap": return "bolt"
        case "orbit": return "square.3.layers.3d"
        case "orbit-handoff": return "paperplane"
        case "orbit-committee": return "person.3"
        case "orbit-advisor": return "sparkles"
        case "supervised": return "shield"
        case "auto": return "checkmark.shield"
        case "edits", "file_pen": return "pencil.line"
        case "full": return "shield.slash"
        case "terminal": return "apple.terminal"
        case "new": return "square.and.pencil"
        case "settings": return "gearshape"
        default: return "terminal"
        }
    }

    private static func scoreMatch(_ cmd: OrbitSlashCommandItem, queryLower q: String) -> Int {
        let slug = (cmd.command.hasPrefix("/") ? String(cmd.command.dropFirst()) : cmd.command).lowercased()
        let id = cmd.id.lowercased()
        let label = cmd.label.lowercased()
        if slug == q || id == q { return 120 }
        if slug.hasPrefix(q) { return 105 }
        if id.hasPrefix(q) { return 95 }
        if cmd.keywords.contains(where: { $0.lowercased() == q }) { return 88 }
        if cmd.keywords.contains(where: { $0.lowercased().hasPrefix(q) }) { return 78 }
        if slug.contains(q) || id.contains(q) { return 72 }
        if label.contains(q) { return 62 }
        if cmd.keywords.contains(where: { $0.lowercased().contains(q) }) { return 56 }
        if cmd.description.lowercased().contains(q) { return 46 }
        return -1
    }

    public static func filterCommands(
        _ commands: [OrbitSlashCommandItem],
        query: String,
        isDraftSession: Bool = false
    ) -> [OrbitSlashCommandItem] {
        let eligible = isDraftSession ? commands.filter { !isSessionRequired($0) } : commands
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            var grouped: [OrbitSlashCommandGroupId: [OrbitSlashCommandItem]] = [:]
            for g in groupOrder { grouped[g] = [] }
            for cmd in eligible {
                grouped[resolveGroup(cmd), default: []].append(cmd)
            }
            return groupOrder.flatMap { grouped[$0] ?? [] }
        }

        var scored: [(cmd: OrbitSlashCommandItem, score: Int, origIdx: Int)] = []
        for (idx, cmd) in eligible.enumerated() {
            let s = scoreMatch(cmd, queryLower: q)
            if s >= 0 {
                scored.append((cmd, s, idx))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.origIdx < rhs.origIdx
        }
        return scored.map(\.cmd)
    }

    public static func resolveComposerSubmission(
        directive: OrbitComposerInlineDirective?,
        draft: String
    ) -> OrbitComposerSubmissionResolution {
        if directive == .btw {
            return .btw(text: draft.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if directive == .goal {
            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return .goalInspect }
            let low = text.lowercased()
            if goalClearArgs.contains(low) { return .goalClear }
            if low == "edit" { return .goalEdit }
            return .prompt(directive: .goal)
        }
        if directive == nil, let regex = rawPrefixRegex {
            let nsRange = NSRange(draft.startIndex..<draft.endIndex, in: draft)
            if let match = regex.firstMatch(in: draft, options: [], range: nsRange),
               let fullRange = Range(match.range, in: draft),
               let cmdRange = Range(match.range(at: 1), in: draft)
            {
                let cmd = draft[cmdRange].lowercased()
                let rest = draft[fullRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if cmd == "btw" {
                    return .btw(text: rest)
                }
                if rest.isEmpty { return .goalInspect }
                let low = rest.lowercased()
                if goalClearArgs.contains(low) { return .goalClear }
                if low == "edit" { return .goalEdit }
                return .prompt(directive: nil)
            }
        }
        return .prompt(directive: directive)
    }

    /// Mirrors `omni-composer.tsx:resolveComposerEnterAction` for primary vs alternate queue/steer submission.
    public static func resolveComposerEnterAction(
        key: String,
        metaKey: Bool,
        ctrlKey: Bool,
        shiftKey: Bool,
        altKey: Bool,
        enterToSend: Bool,
        isTurnBusy: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior = .queue,
        isAwaitingPermission: Bool = false
    ) -> OrbitComposerEnterAction {
        guard key == "Enter", !altKey else {
            return OrbitComposerEnterAction(submit: false, steerImmediately: false)
        }
        let hasMod = metaKey || ctrlKey
        let canSteer = isTurnBusy && !isAwaitingPermission
        let steerOnPrimary = canSteer && activeTurnSendBehavior == .steer
        let steerOnAlternate = canSteer && activeTurnSendBehavior != .steer

        if enterToSend {
            if hasMod && !shiftKey {
                return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnAlternate)
            }
            if !hasMod && !shiftKey {
                return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnPrimary)
            }
            return OrbitComposerEnterAction(submit: false, steerImmediately: false)
        }

        if hasMod && shiftKey {
            return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnAlternate)
        }
        if hasMod && !shiftKey {
            return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnPrimary)
        }
        return OrbitComposerEnterAction(submit: false, steerImmediately: false)
    }

    public static func resolveTurnPresentation(
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior,
        hasCurrentAgent: Bool,
        isDraft: Bool
    ) -> OrbitComposerTurnPresentation {
        let isTurnBusy = isForegroundRunning || isAwaitingPermission
        if isAwaitingPermission {
            return OrbitComposerTurnPresentation(
                isTurnBusy: isTurnBusy,
                steerOnPrimarySubmit: false,
                tooltipKey: "composer.queueAwaitingApprovalHint",
                placeholderState: .awaitingApproval
            )
        }
        if isForegroundRunning {
            let steer = activeTurnSendBehavior == .steer
            return OrbitComposerTurnPresentation(
                isTurnBusy: isTurnBusy,
                steerOnPrimarySubmit: steer,
                tooltipKey: steer ? "composer.steerFollowUpHint" : "composer.queueFollowUpHint",
                placeholderState: steer ? .runningSteer : .running
            )
        }
        return OrbitComposerTurnPresentation(
            isTurnBusy: false,
            steerOnPrimarySubmit: false,
            tooltipKey: "common.send",
            placeholderState: (!isDraft && hasCurrentAgent) ? .followUp : .defaultPrompt
        )
    }

    /// Resolves all 14+1 contextual composer placeholder states mirroring `omni-composer.tsx:2146-2165`.
    public static func resolvePlaceholderState(
        slashDirective: OrbitComposerInlineDirective?,
        isPersonalAgentSession: Bool,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior,
        hasCurrentAgent: Bool,
        isDraft: Bool
    ) -> OrbitComposerPlaceholderState {
        if let directive = slashDirective {
            switch directive {
            case .btw: return .btw
            case .goal: return .goal
            case .plan: return .plan
            case .review: return .review
            case .compact: return .compact
            case .orbit: return .orbit
            case .orbitHandoff: return .orbitHandoff
            case .orbitCommittee: return .orbitCommittee
            case .orbitAdvisor: return .orbitAdvisor
            }
        }
        if isPersonalAgentSession && !isAwaitingPermission {
            return .personalAgent
        }
        return resolveTurnPresentation(
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            activeTurnSendBehavior: activeTurnSendBehavior,
            hasCurrentAgent: hasCurrentAgent,
            isDraft: isDraft
        ).placeholderState
    }
}

// MARK: - Inline Mentions & Atomic Delete (`apps/desktop/src/lib/inline-mentions.ts`)

public struct OrbitInlineMentionTarget: Equatable, Hashable, Sendable {
    public let token: String
    public let kind: String
    public let path: String?
    public let symbolName: String?
    public let startLine: Int?

    public init(
        token: String,
        kind: String,
        path: String? = nil,
        symbolName: String? = nil,
        startLine: Int? = nil
    ) {
        self.token = token
        self.kind = kind
        self.path = path
        self.symbolName = symbolName
        self.startLine = startLine
    }
}

public struct OrbitInlineMentionSpan: Equatable, Hashable, Sendable {
    /// UTF-16 code unit start offset into draft text.
    public let start: Int
    /// UTF-16 code unit end offset (exclusive) into draft text.
    public let end: Int
    public let mention: OrbitInlineMentionTarget

    public init(start: Int, end: Int, mention: OrbitInlineMentionTarget) {
        self.start = start
        self.end = end
        self.mention = mention
    }
}

public struct OrbitAtomicMentionEditResult: Equatable, Hashable, Sendable {
    public let nextText: String
    /// UTF-16 code unit caret offset after removal.
    public let nextCursor: Int
    public let removedToken: String

    public init(nextText: String, nextCursor: Int, removedToken: String) {
        self.nextText = nextText
        self.nextCursor = nextCursor
        self.removedToken = removedToken
    }
}

public enum OrbitInlineMentionsLogic {
    private static func isMentionWordUnit(_ code: UInt16) -> Bool {
        (code >= 65 && code <= 90) // A-Z
            || (code >= 97 && code <= 122) // a-z
            || (code >= 48 && code <= 57) // 0-9
            || code == 95 // _
            || code == 36 // $
    }

    static func isTokenBoundary(in units: [UInt16], start: Int, length: Int) -> Bool {
        let end = start + length
        if start > 0 && isMentionWordUnit(units[start - 1]) {
            return false
        }
        if end >= units.count { return true }
        let next = units[end]
        if isMentionWordUnit(next) { return false }
        if next == 58 /* : */ {
            // Check for "::" or ":L<digit>"
            if end + 1 < units.count && units[end + 1] == 58 {
                return false
            }
            if end + 2 < units.count,
               units[end + 1] == 76 /* L */,
               units[end + 2] >= 48 && units[end + 2] <= 57
            {
                return false
            }
        }
        return true
    }

    private static func indexOfSubarray(
        _ needle: [UInt16],
        in haystack: [UInt16],
        from startIndex: Int
    ) -> Int? {
        guard !needle.isEmpty, startIndex >= 0, startIndex + needle.count <= haystack.count else {
            return nil
        }
        let limit = haystack.count - needle.count
        for i in startIndex...limit {
            var match = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    match = false
                    break
                }
            }
            if match { return i }
        }
        return nil
    }

    public static func findSpans(
        in text: String,
        mentions: [OrbitInlineMentionTarget]
    ) -> [OrbitInlineMentionSpan] {
        guard !text.isEmpty, !mentions.isEmpty else { return [] }
        let textUnits = Array(text.utf16)
        let sortedMentions = mentions
            .filter { !$0.token.isEmpty }
            .sorted { $0.token.utf16.count > $1.token.utf16.count }

        var candidates: [OrbitInlineMentionSpan] = []
        for mention in sortedMentions {
            let tokenUnits = Array(mention.token.utf16)
            var searchFrom = 0
            while searchFrom <= textUnits.count - tokenUnits.count {
                guard let idx = indexOfSubarray(tokenUnits, in: textUnits, from: searchFrom) else {
                    break
                }
                if isTokenBoundary(in: textUnits, start: idx, length: tokenUnits.count) {
                    candidates.append(
                        OrbitInlineMentionSpan(
                            start: idx,
                            end: idx + tokenUnits.count,
                            mention: mention
                        )
                    )
                }
                searchFrom = idx + 1
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end > rhs.end
        }

        var resolved: [OrbitInlineMentionSpan] = []
        var cursorEnd = 0
        for span in candidates {
            if span.start < cursorEnd { continue }
            resolved.append(span)
            cursorEnd = span.end
        }
        return resolved
    }

    private static func spliceSpanCleanly(
        _ text: String,
        start: Int,
        end: Int
    ) -> (nextText: String, nextCursor: Int) {
        let utf16 = text.utf16
        let safeStart = max(0, min(utf16.count, start))
        let safeEnd = max(safeStart, min(utf16.count, end))
        let startIdx = utf16.index(utf16.startIndex, offsetBy: safeStart)
        let endIdx = utf16.index(utf16.startIndex, offsetBy: safeEnd)

        var left = String(utf16[utf16.startIndex..<startIdx]) ?? ""
        var right = String(utf16[endIdx..<utf16.endIndex]) ?? ""

        if left.hasSuffix(" ") && right.hasPrefix(" ") {
            right.removeFirst()
        } else if left.isEmpty && right.hasPrefix(" ") {
            right.removeFirst()
        } else if right.isEmpty && left.hasSuffix(" ") {
            left.removeLast()
        }
        return (left + right, left.utf16.count)
    }

    public static func resolveAtomicBackspace(
        text: String,
        selectionStart: Int,
        selectionEnd: Int,
        mentions: [OrbitInlineMentionTarget]
    ) -> OrbitAtomicMentionEditResult? {
        guard selectionStart == selectionEnd, selectionStart > 0, !mentions.isEmpty else {
            return nil
        }
        let spans = findSpans(in: text, mentions: mentions)
        for span in spans {
            if selectionStart > span.start && selectionStart <= span.end {
                let spliced = spliceSpanCleanly(text, start: span.start, end: span.end)
                return OrbitAtomicMentionEditResult(
                    nextText: spliced.nextText,
                    nextCursor: spliced.nextCursor,
                    removedToken: span.mention.token
                )
            }
        }
        return nil
    }

    public static func resolveAtomicDelete(
        text: String,
        selectionStart: Int,
        selectionEnd: Int,
        mentions: [OrbitInlineMentionTarget]
    ) -> OrbitAtomicMentionEditResult? {
        guard selectionStart == selectionEnd, selectionStart < text.utf16.count, !mentions.isEmpty else {
            return nil
        }
        let spans = findSpans(in: text, mentions: mentions)
        for span in spans {
            if selectionStart >= span.start && selectionStart < span.end {
                let spliced = spliceSpanCleanly(text, start: span.start, end: span.end)
                return OrbitAtomicMentionEditResult(
                    nextText: spliced.nextText,
                    nextCursor: spliced.nextCursor,
                    removedToken: span.mention.token
                )
            }
        }
        return nil
    }

    public static func removeMention(from text: String, token: String) -> String {
        guard !text.isEmpty, !token.isEmpty else { return text }
        let tokenUnits = Array(token.utf16)
        var current = text
        var guardCount = 0
        while guardCount < 64 {
            guardCount += 1
            let units = Array(current.utf16)
            var foundIdx: Int?
            var searchFrom = 0
            while searchFrom <= units.count - tokenUnits.count {
                guard let idx = indexOfSubarray(tokenUnits, in: units, from: searchFrom) else {
                    break
                }
                if isTokenBoundary(in: units, start: idx, length: tokenUnits.count) {
                    foundIdx = idx
                    break
                }
                searchFrom = idx + 1
            }
            guard let matchStart = foundIdx else { break }
            current = spliceSpanCleanly(current, start: matchStart, end: matchStart + tokenUnits.count).nextText
        }
        return current
    }

    public static func isValidHttpsReferenceUrl(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10, trimmed.count <= 2048 else { return false }
        guard trimmed.lowercased().hasPrefix("https://") else { return false }
        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x1F || scalar.value == 0x7F
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar == "<" || scalar == ">" || scalar == "\"" || scalar == "'"
            {
                return false
            }
        }
        let rest = String(trimmed.dropFirst(8))
        let authority = rest.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first.map(String.init) ?? ""
        guard !authority.isEmpty, !authority.contains("@") else { return false }
        let host = authority.split(separator: ":").first.map(String.init) ?? ""
        let hasAlnum = host.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        return hasAlnum && (host.contains(".") || host.lowercased() == "localhost")
    }

    public static func shortWebUrlLabel(_ url: String) -> String {
        var clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.lowercased().hasPrefix("https://") {
            clean = String(clean.dropFirst(8))
        }
        while clean.hasSuffix("/") {
            clean.removeLast()
        }
        return clean.count <= 44 ? clean : String(clean.prefix(43)) + "…"
    }

    public static func buildFolderTreeSummary(
        folderPath: String,
        workspaceFiles: [String],
        maxEntries: Int = 80
    ) -> (fileCount: Int, treeSummary: String) {
        var cleanFolder = folderPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while cleanFolder.hasSuffix("/") {
            cleanFolder.removeLast()
        }
        guard !cleanFolder.isEmpty else { return (0, "") }

        let prefix = "\(cleanFolder)/"
        var matched: [String] = []
        for raw in workspaceFiles {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
            if norm.hasPrefix(prefix) {
                matched.append(String(norm.dropFirst(prefix.count)))
            }
        }
        matched.sort { $0.localizedCompare($1) == .orderedAscending }
        let total = matched.count
        if total == 0 {
            return (0, "Directory `\(cleanFolder)/` (no indexed files cached yet).")
        }
        let shown = Array(matched.prefix(max(0, maxEntries)))
        var lines = shown.map { "- \($0)" }
        if total > shown.count {
            lines.append("- … (+\(total - shown.count) more files)")
        }
        return (total, lines.joined(separator: "\n"))
    }

    public static func expandClaudeCommandArguments(
        templateContent: String,
        argumentsText: String
    ) -> String {
        let strippedBom = templateContent.hasPrefix("\u{FEFF}")
            ? String(templateContent.dropFirst())
            : templateContent
        // Normalize CRLF and CR -> LF before frontmatter detection so Swift's `\r\n` grapheme
        // cluster never breaks `dropFirst` counts or `firstIndex(of: "\n")`.
        let normalized = strippedBom
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var body = normalized
        if normalized.hasPrefix("---\n") {
            let rest = String(normalized.dropFirst(4))
            let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
            var offset = rest.startIndex
            for line in lines {
                let lineStr = String(line)
                let afterLine: String.Index
                if let nlIdx = rest[offset...].firstIndex(of: "\n") {
                    afterLine = rest.index(after: nlIdx)
                } else {
                    afterLine = rest.endIndex
                }
                if lineStr == "---" || lineStr == "..." {
                    body = String(rest[afterLine...])
                    break
                }
                offset = afterLine
            }
        }
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArgs = argumentsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanBody.contains("$ARGUMENTS") {
            return cleanBody
                .replacingOccurrences(of: "$ARGUMENTS", with: cleanArgs)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleanArgs.isEmpty { return cleanBody }
        if cleanBody.isEmpty { return cleanArgs }
        return "\(cleanBody)\n\n\(cleanArgs)"
    }
}

// MARK: - Symbol Mentions (`apps/desktop/src/lib/symbol-mentions.ts`)

public struct OrbitParsedSymbolMentionQuery: Equatable, Hashable, Sendable {
    public let symbolOnly: Bool
    public let query: String

    public init(symbolOnly: Bool, query: String) {
        self.symbolOnly = symbolOnly
        self.query = query
    }
}

public struct OrbitSymbolKindGlyphMeta: Equatable, Hashable, Sendable {
    public let glyph: String
    public let label: String

    public init(glyph: String, label: String) {
        self.glyph = glyph
        self.label = label
    }
}

public struct OrbitSymbolMentionTarget: Equatable, Hashable, Sendable {
    public let symbolName: String
    public let path: String
    public let startLine: Int
    public let container: String?

    public init(symbolName: String, path: String, startLine: Int, container: String? = nil) {
        self.symbolName = symbolName
        self.path = path
        self.startLine = startLine
        self.container = container
    }
}

public struct OrbitMentionCandidateItem: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let kind: String
    public let tokenLabel: String
    public let title: String
    public let subtitle: String
    public let filePath: String
    public let score: Int

    public init(
        key: String,
        kind: String,
        tokenLabel: String,
        title: String,
        subtitle: String,
        filePath: String,
        score: Int
    ) {
        self.key = key
        self.kind = kind
        self.tokenLabel = tokenLabel
        self.title = title
        self.subtitle = subtitle
        self.filePath = filePath
        self.score = score
    }
}

public enum OrbitSymbolMentionsLogic {
    public static func parseSymbolMentionQuery(_ rawQuery: String) -> OrbitParsedSymbolMentionQuery {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        let lower = trimmed.lowercased()
        if lower.hasPrefix("sym:") {
            return OrbitParsedSymbolMentionQuery(
                symbolOnly: true,
                query: String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        if trimmed.hasPrefix("#") {
            return OrbitParsedSymbolMentionQuery(
                symbolOnly: true,
                query: String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return OrbitParsedSymbolMentionQuery(symbolOnly: false, query: trimmed)
    }

    public static func symbolKindGlyph(_ kind: String) -> OrbitSymbolKindGlyphMeta {
        switch kind.lowercased() {
        case "fn", "function":
            return OrbitSymbolKindGlyphMeta(glyph: "ƒ", label: "fn")
        case "method":
            return OrbitSymbolKindGlyphMeta(glyph: "ƒ", label: "method")
        case "struct":
            return OrbitSymbolKindGlyphMeta(glyph: "S", label: "struct")
        case "class":
            return OrbitSymbolKindGlyphMeta(glyph: "C", label: "class")
        case "enum":
            return OrbitSymbolKindGlyphMeta(glyph: "E", label: "enum")
        case "trait", "interface", "protocol":
            return OrbitSymbolKindGlyphMeta(glyph: "T", label: kind.lowercased())
        case "type":
            return OrbitSymbolKindGlyphMeta(glyph: "T", label: "type")
        case "const", "static":
            return OrbitSymbolKindGlyphMeta(glyph: "K", label: "const")
        case "module", "namespace":
            return OrbitSymbolKindGlyphMeta(glyph: "M", label: "mod")
        default:
            return OrbitSymbolKindGlyphMeta(glyph: "#", label: kind.isEmpty ? "symbol" : kind)
        }
    }

    public static func formatSymbolMentionToken(_ name: String) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isWhitespace }
        return "@\(clean)"
    }

    public static func containsInlineMentionToken(draft: String, token: String) -> Bool {
        guard !draft.isEmpty, !token.isEmpty else { return false }
        let target = OrbitInlineMentionTarget(token: token, kind: "code_symbol")
        return !OrbitInlineMentionsLogic.findSpans(in: draft, mentions: [target]).isEmpty
    }

    /// Computes a disambiguated inline symbol token:
    /// `@SymbolName` -> `@Container::SymbolName` -> `@SymbolName:L<startLine>` -> `@basename:SymbolName:L<startLine>`.
    public static func resolveDisambiguatedSymbolToken(
        target: OrbitSymbolMentionTarget,
        existingInline: [OrbitInlineMentionTarget],
        currentDraft: String
    ) -> String {
        func isSameSymbol(_ m: OrbitInlineMentionTarget) -> Bool {
            m.kind == "code_symbol"
                && m.path == target.path
                && m.symbolName == target.symbolName
                && m.startLine == target.startLine
        }

        if let existingSame = existingInline.first(where: isSameSymbol),
           containsInlineMentionToken(draft: currentDraft, token: existingSame.token)
        {
            return existingSame.token
        }

        func collides(_ candidate: String) -> Bool {
            existingInline.contains { m in
                !isSameSymbol(m)
                    && m.token == candidate
                    && containsInlineMentionToken(draft: currentDraft, token: m.token)
            }
        }

        let cleanSymbol = target.symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isWhitespace }
        let base = "@\(cleanSymbol)"
        if !collides(base) {
            return base
        }

        if let container = target.container?.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter({ !$0.isWhitespace }),
           !container.isEmpty
        {
            let qualified = "@\(container)::\(cleanSymbol)"
            if !collides(qualified) {
                return qualified
            }
        }

        let safeLine = max(1, target.startLine)
        let lineQualified = "\(base):L\(safeLine)"
        if !collides(lineQualified) {
            return lineQualified
        }

        let basename = OrbitProjectMatcher.basenameOfProjectPath(target.path)
            .filter { !$0.isWhitespace }
        return "@\(basename):\(cleanSymbol):L\(safeLine)"
    }

    public static func mergeMentionCandidates(
        baseCandidates: [OrbitMentionCandidateItem],
        symbolCandidates: [OrbitMentionCandidateItem],
        symbolOnly: Bool,
        maxTotal: Int = 16
    ) -> [OrbitMentionCandidateItem] {
        var seen = Set<String>()
        var out: [OrbitMentionCandidateItem] = []

        if symbolOnly {
            for sym in symbolCandidates {
                if out.count >= maxTotal { break }
                if seen.insert(sym.key).inserted { out.append(sym) }
            }
            return out
        }

        let maxBase = symbolCandidates.isEmpty ? maxTotal : min(8, maxTotal)
        for item in baseCandidates {
            if out.count >= maxBase { break }
            if seen.insert(item.key).inserted { out.append(item) }
        }
        for sym in symbolCandidates {
            if out.count >= maxTotal { break }
            if seen.insert(sym.key).inserted { out.append(sym) }
        }
        return out
    }

    public static func extractLineSnippet(
        fileContent: String,
        startLine: Int,
        endLine: Int,
        maxChars: Int = 6_000
    ) -> String {
        guard !fileContent.isEmpty else { return "" }
        let lines = fileContent
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let safeStart = max(1, startLine)
        guard safeStart <= lines.count else { return "" }
        let safeEnd = min(lines.count, max(safeStart, endLine), safeStart + 180)
        var formatted: [String] = []
        var charCount = 0
        for lineNo in safeStart...safeEnd {
            let row = "\(lineNo) | \(lines[lineNo - 1])"
            if charCount + row.count + 1 > maxChars {
                if formatted.isEmpty {
                    formatted.append(String(row.prefix(max(0, maxChars))))
                }
                formatted.append("… (truncated)")
                break
            }
            formatted.append(row)
            charCount += row.count + 1
        }
        return formatted.joined(separator: "\n")
    }
}

// MARK: - Model Metadata & 3-Level Antigravity Grouping (`apps/desktop/src/lib/model-metadata.ts`)

public enum OrbitReasoningEffort: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case off
    case low
    case medium
    case high
    case xhigh
    case max
    case ultra

    public var defaultLabel: String {
        switch self {
        case .off: return "Off"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra High"
        case .max: return "Max"
        case .ultra: return "Ultra"
        }
    }

    public var defaultDescription: String {
        switch self {
        case .off: return "Thinking disabled"
        case .low: return "Fast & concise"
        case .medium: return "Balanced speed & depth"
        case .high: return "Greater reasoning depth"
        case .xhigh: return "Extra deep reasoning"
        case .max: return "Maximum reasoning budget"
        case .ultra: return "Max reasoning + delegation"
        }
    }
}

public struct OrbitThinkingOptionItem: Codable, Equatable, Hashable, Sendable {
    public let effort: OrbitReasoningEffort
    public let label: String
    public let description: String

    public init(effort: OrbitReasoningEffort, label: String, description: String = "") {
        self.effort = effort
        self.label = label
        self.description = description
    }
}

public struct OrbitModelSpecItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let isDefault: Bool

    public init(id: String, label: String, isDefault: Bool = false) {
        self.id = id
        self.label = label
        self.isDefault = isDefault
    }
}

public struct OrbitBrowsedModelLeaf: Identifiable, Equatable, Hashable, Sendable {
    public let key: String
    public let id: String
    public let label: String
    public let description: String
    public let defaultEffort: OrbitReasoningEffort?
    public let thinkingOptions: [OrbitThinkingOptionItem]
    public let supportsFastMode: Bool

    public init(
        key: String,
        id: String,
        label: String,
        description: String = "",
        defaultEffort: OrbitReasoningEffort? = nil,
        thinkingOptions: [OrbitThinkingOptionItem] = [],
        supportsFastMode: Bool = false
    ) {
        self.key = key
        self.id = id
        self.label = label
        self.description = description
        self.defaultEffort = defaultEffort
        self.thinkingOptions = thinkingOptions
        self.supportsFastMode = supportsFastMode
    }
}

public enum OrbitBrowsedModelEntry: Equatable, Hashable, Sendable {
    case model(OrbitBrowsedModelLeaf)
    case group(key: String, label: String, children: [OrbitBrowsedModelLeaf])
}

public enum OrbitModelMetadataLogic {
    private static let agyEffortRegex = try? NSRegularExpression(
        pattern: #"^(.*)-(xhigh|ultra|medium|high|low|max)$"#,
        options: [.caseInsensitive]
    )
    private static let date8SuffixRegex = try? NSRegularExpression(pattern: #"-\d{8}$"#)
    private static let dateIsoSuffixRegex = try? NSRegularExpression(pattern: #"-\d{4}-\d{2}-\d{2}$"#)
    private static let tagSuffixRegex = try? NSRegularExpression(
        pattern: #"-(?:latest|preview(?:-[a-z0-9-]+)?|exp(?:-[a-z0-9-]+)?)$"#,
        options: [.caseInsensitive]
    )
    private static let gptRegex = try? NSRegularExpression(
        pattern: #"^gpt-(\d+(?:[.-]\d+)?)(?:-(.+))?$"#,
        options: [.caseInsensitive]
    )
    private static let oSeriesRegex = try? NSRegularExpression(
        pattern: #"^(o\d+)(?:-(.+))?$"#,
        options: [.caseInsensitive]
    )
    private static let versionDashRegex = try? NSRegularExpression(pattern: #"(\d+)-(\d+)(?=-|$)"#)
    private static let orchestratorParenRegex = try? NSRegularExpression(
        pattern: #"^orchestrator\s*\(([^)]+)\)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let orchestratorIdRegex = try? NSRegularExpression(
        pattern: #"orchestrator[-_](.+)$"#,
        options: [.caseInsensitive]
    )

    public static let providerDisplayLabels: [String: String] = [
        "claude_code": "Claude Code",
        "codex": "Codex",
        "antigravity": "Antigravity",
        "opencode": "OpenCode",
        "gemini_cli": "Gemini CLI",
        "cursor_agent": "Cursor Agent",
        "copilot": "GitHub Copilot",
        "goose": "Goose",
        "pi": "Pi",
        "kimi": "Kimi CLI",
        "cline": "Cline",
        "mistral_vibe": "Mistral Vibe",
        "augment": "Augment",
        "acp": "ACP Agent",
    ]

    public static func formatProviderDisplayName(_ provider: String) -> String {
        if let label = providerDisplayLabels[provider] {
            return label
        }
        return provider.replacingOccurrences(of: "_", with: " ")
    }

    public static func stripAgyEffortSuffix(
        _ modelId: String
    ) -> (baseId: String, inferredEffort: OrbitReasoningEffort?) {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "gpt-oss-120b-medium" {
            return (trimmed, nil)
        }
        guard let regex = agyEffortRegex else { return (trimmed, nil) }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, options: [], range: range),
              let baseRange = Range(match.range(at: 1), in: trimmed),
              let effortRange = Range(match.range(at: 2), in: trimmed),
              let effort = OrbitReasoningEffort(rawValue: trimmed[effortRange].lowercased())
        else {
            return (trimmed, nil)
        }
        return (String(trimmed[baseRange]), effort)
    }

    private static func replaceRegex(_ text: String, _ regex: NSRegularExpression?, with template: String) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func capitalizeFirst(_ word: String) -> String {
        guard let first = word.first else { return word }
        return String(first).uppercased() + word.dropFirst()
    }

    public static func prettifyModelSlug(_ rawId: String, provider: String? = nil) -> String {
        var cleaned = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = replaceRegex(cleaned, date8SuffixRegex, with: "")
        cleaned = replaceRegex(cleaned, dateIsoSuffixRegex, with: "")
        cleaned = replaceRegex(cleaned, tagSuffixRegex, with: "")

        if provider == "antigravity" {
            cleaned = stripAgyEffortSuffix(cleaned).baseId
        } else if provider == "claude_code" && cleaned.lowercased().hasPrefix("claude-") {
            cleaned = String(cleaned.dropFirst(7))
        }

        if let regex = gptRegex {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if let match = regex.firstMatch(in: cleaned, options: [], range: range),
               let verRange = Range(match.range(at: 1), in: cleaned)
            {
                let ver = cleaned[verRange].replacingOccurrences(of: "-", with: ".")
                if match.range(at: 2).location != NSNotFound,
                   let restRange = Range(match.range(at: 2), in: cleaned)
                {
                    let rest = cleaned[restRange]
                        .split(separator: "-")
                        .map { capitalizeFirst(String($0)) }
                        .joined(separator: " ")
                    return "GPT \(ver) \(rest)"
                }
                return "GPT \(ver)"
            }
        }

        if let regex = oSeriesRegex {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if let match = regex.firstMatch(in: cleaned, options: [], range: range),
               let baseRange = Range(match.range(at: 1), in: cleaned)
            {
                let base = cleaned[baseRange].lowercased()
                if match.range(at: 2).location != NSNotFound,
                   let restRange = Range(match.range(at: 2), in: cleaned)
                {
                    let rest = cleaned[restRange]
                        .split(separator: "-")
                        .map { capitalizeFirst(String($0)) }
                        .joined(separator: " ")
                    return "\(base) \(rest)"
                }
                return base
            }
        }

        cleaned = replaceRegex(cleaned, versionDashRegex, with: "$1.$2")
        return cleaned
            .split(separator: "-")
            .map { sub -> String in
                let word = String(sub)
                if let first = word.first, first.isASCII && first.isNumber {
                    return word
                }
                return capitalizeFirst(word)
            }
            .joined(separator: " ")
    }

    public static func resolveActiveModelSpec(
        provider: String,
        models: [OrbitModelSpecItem],
        rawModelId: String?
    ) -> OrbitModelSpecItem? {
        guard !models.isEmpty else { return nil }
        guard let rawModelId, !rawModelId.isEmpty else {
            return models.first(where: \.isDefault) ?? models.first
        }
        let lowered = rawModelId.lowercased()
        if let exact = models.first(where: { $0.id.lowercased() == lowered }) {
            return exact
        }
        if provider == "antigravity" {
            let stripped = stripAgyEffortSuffix(rawModelId).baseId.lowercased()
            if let byBase = models.first(where: { $0.id.lowercased() == stripped }) {
                return byBase
            }
        }
        if provider == "claude_code" {
            if let byFamily = models.first(where: { $0.id.lowercased().contains("-\(lowered)-") }) {
                return byFamily
            }
        }
        return nil
    }

    public static func isAntigravityOrchestratorModel(modelId: String, label: String = "") -> Bool {
        let idLower = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if idLower.contains("orchestrator") { return true }
        let labelTrimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = orchestratorParenRegex {
            let range = NSRange(labelTrimmed.startIndex..<labelTrimmed.endIndex, in: labelTrimmed)
            if regex.firstMatch(in: labelTrimmed, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    private static func resolveOrchestratorSubModelLabel(
        _ leaf: OrbitBrowsedModelLeaf,
        siblings: [OrbitBrowsedModelLeaf]
    ) -> String {
        var token = ""
        let trimmedLabel = leaf.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = orchestratorParenRegex {
            let range = NSRange(trimmedLabel.startIndex..<trimmedLabel.endIndex, in: trimmedLabel)
            if let match = regex.firstMatch(in: trimmedLabel, options: [], range: range),
               let tokenRange = Range(match.range(at: 1), in: trimmedLabel)
            {
                token = trimmedLabel[tokenRange].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if token.isEmpty {
            let trimmedId = leaf.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if let regex = orchestratorIdRegex {
                let range = NSRange(trimmedId.startIndex..<trimmedId.endIndex, in: trimmedId)
                if let match = regex.firstMatch(in: trimmedId, options: [], range: range),
                   let tokenRange = Range(match.range(at: 1), in: trimmedId)
                {
                    token = trimmedId[tokenRange]
                        .replacingOccurrences(of: "-", with: " ")
                        .replacingOccurrences(of: "_", with: " ")
                        .split(whereSeparator: { $0.isWhitespace })
                        .joined(separator: " ")
                }
            }
        }
        if token.isEmpty { return leaf.label }
        let tokenLower = token.lowercased()
        if let sibling = siblings.first(where: { m in
            let ml = m.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ml == tokenLower
                || ml.hasSuffix(" \(tokenLower)")
                || m.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("-\(tokenLower)")
        }) {
            return sibling.label
        }
        return token
    }

    /// 3-level Antigravity orchestrator grouping mirroring `model-metadata.ts:groupAntigravityOrchestratorModels`.
    public static func groupAntigravityOrchestratorModels(
        provider: String,
        leaves: [OrbitBrowsedModelLeaf]
    ) -> [OrbitBrowsedModelEntry] {
        guard provider == "antigravity" else {
            return leaves.map { .model($0) }
        }
        let orchestrators = leaves.filter { isAntigravityOrchestratorModel(modelId: $0.id, label: $0.label) }
        guard orchestrators.count >= 2 else {
            return leaves.map { .model($0) }
        }

        let siblings = leaves.filter { !isAntigravityOrchestratorModel(modelId: $0.id, label: $0.label) }
        let groupedChildren = orchestrators.map { leaf in
            OrbitBrowsedModelLeaf(
                key: leaf.key,
                id: leaf.id,
                label: resolveOrchestratorSubModelLabel(leaf, siblings: siblings),
                description: leaf.description,
                defaultEffort: leaf.defaultEffort,
                thinkingOptions: leaf.thinkingOptions,
                supportsFastMode: leaf.supportsFastMode
            )
        }

        var result: [OrbitBrowsedModelEntry] = []
        var insertedGroup = false
        for leaf in leaves {
            if isAntigravityOrchestratorModel(modelId: leaf.id, label: leaf.label) {
                if !insertedGroup {
                    insertedGroup = true
                    result.append(.group(key: "group:orchestrator", label: "Orchestrator", children: groupedChildren))
                }
                continue
            }
            result.append(.model(leaf))
        }
        return result
    }

    public static func estimateContextWindowLabel(provider: String, modelId: String?) -> String? {
        if provider == "acp" { return nil }
        let m = (modelId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let is1m = m.contains("1m") || m.contains("[1m]")
        if m.contains("opus") || m.contains("sonnet") { return is1m ? "1M" : "200K" }
        if m.contains("haiku") { return "200K" }
        if m.contains("gpt-5") && (m.contains("mini") || m.contains("nano")) { return "400K" }
        if m.contains("gpt-5") || m.contains("codex") { return "272K" }
        if m.contains("o4-mini") || m.contains("o3") { return "200K" }
        if m.contains("gpt-4.1") { return "1M" }
        if m.contains("gpt-4o") { return "128K" }
        if m.contains("gemini") { return "1M" }
        if m.contains("deepseek") { return "128K" }
        if m.contains("kimi") || m.contains("moonshot") || m.contains("qwen") { return "256K" }

        switch provider {
        case "claude_code": return "200K"
        case "codex": return "272K"
        case "antigravity", "gemini_cli": return "1M"
        case "kimi": return "256K"
        default: return nil
        }
    }
}
