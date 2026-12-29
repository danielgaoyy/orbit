#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

// MARK: - Stage Live Activity Wave (Desktop `stage-activity-wave-model.ts` Parity)

public enum OrbitStageActivityBackgroundTaskKind: String, Equatable, Hashable, Sendable {
    case shell
    case wakeup
    case queued
    case timer
}

public struct OrbitStageActivityBackgroundTask: Equatable, Hashable, Sendable {
    public let id: String
    public let kind: OrbitStageActivityBackgroundTaskKind
    public let title: String?
    public let command: String?

    public init(
        id: String,
        kind: OrbitStageActivityBackgroundTaskKind = .shell,
        title: String? = nil,
        command: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.command = command
    }
}

public enum OrbitStageActivityPartKind: String, Equatable, Hashable, Sendable {
    case awaitingSubagents
    case runningSubagents
    case backgroundTasks
    case timers
    case goal
}

public enum OrbitStageActivityTone: String, Equatable, Hashable, Sendable {
    case warning
    case normal
}

public enum OrbitStageActivityPrimarySection: String, Equatable, Hashable, Sendable {
    case subagents
    case tasks
    case goals
}

public struct OrbitStageActivityPart: Equatable, Hashable, Sendable {
    public let kind: OrbitStageActivityPartKind
    public let count: Int
    public let tone: OrbitStageActivityTone

    public init(kind: OrbitStageActivityPartKind, count: Int, tone: OrbitStageActivityTone) {
        self.kind = kind
        self.count = count
        self.tone = tone
    }
}

public struct OrbitStageActivityInput: Equatable, Hashable, Sendable {
    public let runningSubagentsCount: Int
    public let awaitingSubagentsCount: Int
    public let runningBackgroundTasks: [OrbitStageActivityBackgroundTask]
    public let armedTimersCount: Int
    public let hasActiveGoal: Bool
    public let isForegroundRunning: Bool

    public init(
        runningSubagentsCount: Int,
        awaitingSubagentsCount: Int,
        runningBackgroundTasks: [OrbitStageActivityBackgroundTask],
        armedTimersCount: Int,
        hasActiveGoal: Bool,
        isForegroundRunning: Bool = false
    ) {
        self.runningSubagentsCount = runningSubagentsCount
        self.awaitingSubagentsCount = awaitingSubagentsCount
        self.runningBackgroundTasks = runningBackgroundTasks
        self.armedTimersCount = armedTimersCount
        self.hasActiveGoal = hasActiveGoal
        self.isForegroundRunning = isForegroundRunning
    }
}

public struct OrbitStageActivitySummary: Equatable, Hashable, Sendable {
    public let parts: [OrbitStageActivityPart]
    public let secondaryHint: String?
    public let tone: OrbitStageActivityTone
    public let primarySection: OrbitStageActivityPrimarySection

    public init(
        parts: [OrbitStageActivityPart],
        secondaryHint: String?,
        tone: OrbitStageActivityTone,
        primarySection: OrbitStageActivityPrimarySection
    ) {
        self.parts = parts
        self.secondaryHint = secondaryHint
        self.tone = tone
        self.primarySection = primarySection
    }
}

public struct OrbitStageManagedSubagentRecord: Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String
    public let title: String
    public let depth: Int
    public let isArchived: Bool
    public let isAwaitingPermission: Bool
    public let isRunning: Bool
    public let fallbackPrompt: String?

    public init(
        hostId: String,
        agentId: String,
        title: String,
        depth: Int = 1,
        isArchived: Bool = false,
        isAwaitingPermission: Bool = false,
        isRunning: Bool = false,
        fallbackPrompt: String? = nil
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.depth = depth
        self.isArchived = isArchived
        self.isAwaitingPermission = isAwaitingPermission
        self.isRunning = isRunning
        self.fallbackPrompt = fallbackPrompt
    }
}

public struct OrbitStageProviderSubagentRecord: Equatable, Hashable, Sendable {
    public let subagentId: String
    public let title: String
    public let subtitle: String?
    public let isArchived: Bool
    public let isRunning: Bool

    public init(
        subagentId: String,
        title: String,
        subtitle: String? = nil,
        isArchived: Bool = false,
        isRunning: Bool = false
    ) {
        self.subagentId = subagentId
        self.title = title
        self.subtitle = subtitle
        self.isArchived = isArchived
        self.isRunning = isRunning
    }
}

public struct OrbitStageInsightSubagentRecord: Equatable, Hashable, Sendable {
    public let id: String
    public let role: String
    public let childAgentId: String?
    public let providerSubagentId: String?
    public let isRunning: Bool
    public let isCompleted: Bool
    public let isFailed: Bool

    public init(
        id: String,
        role: String,
        childAgentId: String? = nil,
        providerSubagentId: String? = nil,
        isRunning: Bool = false,
        isCompleted: Bool = false,
        isFailed: Bool = false
    ) {
        self.id = id
        self.role = role
        self.childAgentId = childAgentId
        self.providerSubagentId = providerSubagentId
        self.isRunning = isRunning
        self.isCompleted = isCompleted
        self.isFailed = isFailed
    }
}

public enum OrbitStageActiveSubagentTarget: Equatable, Hashable, Sendable {
    case managed(hostId: String, agentId: String, title: String, fallbackPrompt: String?)
    case provider(subagentId: String, title: String, fallbackPrompt: String?)
}

public struct OrbitStageActiveSubagentSummary: Equatable, Hashable, Sendable {
    public let runningCount: Int
    public let awaitingCount: Int
    public let firstActive: OrbitStageActiveSubagentTarget?

    public init(
        runningCount: Int,
        awaitingCount: Int,
        firstActive: OrbitStageActiveSubagentTarget?
    ) {
        self.runningCount = runningCount
        self.awaitingCount = awaitingCount
        self.firstActive = firstActive
    }
}

public struct OrbitStageTimerRecord: Equatable, Hashable, Sendable {
    public let id: String
    public let agentId: String
    public let isArmed: Bool

    public init(id: String, agentId: String, isArmed: Bool) {
        self.id = id
        self.agentId = agentId
        self.isArmed = isArmed
    }
}

public enum OrbitStageActivityWaveLogic {
    public static let maxSecondaryHintChars = 60
    public static let maxSubagentLineageDepth = 8

    private static let genericSubagentTitles: Set<String> = [
        "subagent", "agent", "self", "research", "worker", "peer", "assistant", "helper", "task",
    ]

    private static let englishTimerWordRegex = try? NSRegularExpression(
        pattern: #"\btimers?\b"#,
        options: [.caseInsensitive]
    )
    private static let englishTimerCountRegex = try? NSRegularExpression(
        pattern: #"\b(\d+)\s+timers?\b"#,
        options: [.caseInsensitive]
    )
    private static let chineseTimerCountRegex = try? NSRegularExpression(
        pattern: #"(\d+)\s*个?定时器"#,
        options: []
    )
    private static let japaneseTimerCountRegex = try? NSRegularExpression(
        pattern: #"タイマー\s*(\d+)"#,
        options: []
    )

    /// Classifies `FfiSessionBackgroundTaskKind.wakeup` entries (`wakeup:` synthetic waits vs
    /// legacy pre-Timer wakeup IDs); concrete timers now map directly via `.timer`.
    public static func mapFfiWakeupTaskKind(id: String) -> OrbitStageActivityBackgroundTaskKind {
        id.hasPrefix("wakeup:") ? .wakeup : .timer
    }

    public static func formatConciseTaskHint(_ task: OrbitStageActivityBackgroundTask?) -> String? {
        guard let task else { return nil }
        let titleTrimmed = task.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cmdTrimmed = task.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = titleTrimmed.isEmpty ? cmdTrimmed : titleTrimmed
        guard !source.isEmpty else { return nil }
        let collapsed = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxSecondaryHintChars {
            return collapsed
        }
        var prefix = String(collapsed.prefix(maxSecondaryHintChars - 1))
        while let last = prefix.last, last.isWhitespace {
            prefix.removeLast()
        }
        return "\(prefix)…"
    }

    public static func isSyntheticTimerWakeupTask(_ task: OrbitStageActivityBackgroundTask) -> Bool {
        guard task.kind == .wakeup else { return false }
        let title = task.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return false }
        if title.contains("定时器") || title.contains("タイマー") {
            return true
        }
        guard let regex = englishTimerWordRegex else { return false }
        let range = NSRange(title.startIndex..<title.endIndex, in: title)
        return regex.firstMatch(in: title, options: [], range: range) != nil
    }

    public static func parseSyntheticTimerWakeupCount(_ task: OrbitStageActivityBackgroundTask) -> Int {
        let title = task.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return 1 }
        let nsRange = NSRange(title.startIndex..<title.endIndex, in: title)
        for regex in [englishTimerCountRegex, chineseTimerCountRegex, japaneseTimerCountRegex] {
            guard let regex,
                  let match = regex.firstMatch(in: title, options: [], range: nsRange),
                  match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: title),
                  let parsed = Int(title[captureRange]),
                  parsed > 0 else {
                continue
            }
            return parsed
        }
        return 1
    }

    /// Exact mirror of Desktop `summarizeStageLiveActivity` (`stage-activity-wave-model.ts`).
    public static func summarize(_ input: OrbitStageActivityInput) -> OrbitStageActivitySummary? {
        let isForegroundRunning = input.isForegroundRunning
        let awaitingSubagents = max(0, input.awaitingSubagentsCount)
        let runningSubagents = isForegroundRunning ? 0 : max(0, input.runningSubagentsCount)
        let bgTasks = isForegroundRunning ? [] : input.runningBackgroundTasks

        var seenConcreteTimerIds = Set<String>()
        var concreteTimerTasks: [OrbitStageActivityBackgroundTask] = []
        var wakeupTimerTasks: [OrbitStageActivityBackgroundTask] = []
        var nonTimerBgTasks: [OrbitStageActivityBackgroundTask] = []

        for task in bgTasks {
            if task.kind == .timer {
                if seenConcreteTimerIds.insert(task.id).inserted {
                    concreteTimerTasks.append(task)
                }
            } else if isSyntheticTimerWakeupTask(task) {
                wakeupTimerTasks.append(task)
            } else {
                nonTimerBgTasks.append(task)
            }
        }

        let bgCount = nonTimerBgTasks.count
        let conditionalTimers = isForegroundRunning ? 0 : max(0, input.armedTimersCount)
        let providerTimerCount = !concreteTimerTasks.isEmpty
            ? concreteTimerTasks.count
            : wakeupTimerTasks.reduce(0) { $0 + parseSyntheticTimerWakeupCount($1) }
        let armedTimers = conditionalTimers + providerTimerCount
        let showGoal = !isForegroundRunning
            && input.hasActiveGoal
            && runningSubagents == 0
            && awaitingSubagents == 0
            && bgCount == 0
            && armedTimers == 0

        var parts: [OrbitStageActivityPart] = []
        if awaitingSubagents > 0 {
            parts.append(OrbitStageActivityPart(kind: .awaitingSubagents, count: awaitingSubagents, tone: .warning))
        }
        if runningSubagents > 0 {
            parts.append(OrbitStageActivityPart(kind: .runningSubagents, count: runningSubagents, tone: .normal))
        }
        if bgCount > 0 {
            parts.append(OrbitStageActivityPart(kind: .backgroundTasks, count: bgCount, tone: .normal))
        }
        if armedTimers > 0 {
            parts.append(OrbitStageActivityPart(kind: .timers, count: armedTimers, tone: .normal))
        }
        if showGoal {
            parts.append(OrbitStageActivityPart(kind: .goal, count: 1, tone: .normal))
        }

        guard !parts.isEmpty else { return nil }

        let soleConcreteTimer: OrbitStageActivityBackgroundTask? =
            (bgCount == 0
                && runningSubagents == 0
                && awaitingSubagents == 0
                && armedTimers == 1
                && concreteTimerTasks.count == 1)
            ? concreteTimerTasks[0]
            : nil
        let secondaryHint: String? =
            (bgCount == 1 && runningSubagents == 0 && awaitingSubagents == 0 && armedTimers == 0)
            ? formatConciseTaskHint(nonTimerBgTasks[0])
            : (soleConcreteTimer != nil ? formatConciseTaskHint(soleConcreteTimer) : nil)

        let primarySection: OrbitStageActivityPrimarySection = {
            if awaitingSubagents > 0 || runningSubagents > 0 {
                return .subagents
            }
            if bgCount > 0 {
                return .tasks
            }
            if conditionalTimers > 0 {
                return .goals
            }
            if !concreteTimerTasks.isEmpty || !wakeupTimerTasks.isEmpty {
                return .tasks
            }
            return .goals
        }()

        return OrbitStageActivitySummary(
            parts: parts,
            secondaryHint: secondaryHint,
            tone: awaitingSubagents > 0 ? .warning : .normal,
            primarySection: primarySection
        )
    }

    private static func normalizeSubagentName(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("@") {
            trimmed.removeFirst()
        }
        let replaced = trimmed.map { ch -> Character in
            if ch == "-" || ch == "_" || ch.isWhitespace { return " " }
            return ch
        }
        return String(replaced).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Deduplicates managed descendants, provider-native subagents, and stage insight entries
    /// following Desktop `resolveSessionSubagents` + `summarizeActiveSubagents`.
    public static func summarizeActiveSubagents(
        managed: [OrbitStageManagedSubagentRecord],
        archivedManagedIds extraArchivedManagedIds: Set<String> = [],
        provider: [OrbitStageProviderSubagentRecord],
        insights: [OrbitStageInsightSubagentRecord],
        parentSettled: Bool
    ) -> OrbitStageActiveSubagentSummary {
        var managedById: [String: OrbitStageManagedSubagentRecord] = [:]
        var managedOrder: [String] = []
        var archivedManagedIds = extraArchivedManagedIds
        for entry in managed {
            if entry.isArchived {
                archivedManagedIds.insert(entry.agentId)
                continue
            }
            if managedById[entry.agentId] == nil {
                managedById[entry.agentId] = entry
                managedOrder.append(entry.agentId)
            }
        }

        var providerById: [String: OrbitStageProviderSubagentRecord] = [:]
        var providerOrder: [String] = []
        for entry in provider {
            if providerById[entry.subagentId] == nil {
                providerById[entry.subagentId] = entry
                providerOrder.append(entry.subagentId)
            }
        }

        // Reserve real ID-bearing calls first and reconcile single unambiguous title-matched launches.
        var managedInsightIdByChildId: [String: String] = [:]
        var claimedCallIds = Set<String>()
        var launchesByTitle: [String: Int?] = [:]
        for (idx, sa) in insights.enumerated() {
            if let childId = sa.childAgentId, !childId.isEmpty {
                if !sa.id.isEmpty { claimedCallIds.insert(sa.id) }
                if managedInsightIdByChildId[childId] == nil || sa.id != childId {
                    managedInsightIdByChildId[childId] = sa.id
                }
            } else if sa.providerSubagentId == nil && (sa.isRunning || sa.isCompleted) {
                let title = normalizeSubagentName(sa.role)
                if !title.isEmpty && !genericSubagentTitles.contains(title) {
                    launchesByTitle[title] = launchesByTitle[title] == nil ? idx : .some(nil)
                }
            }
        }

        var cardsByTitle: [String: String?] = [:]
        for childId in managedOrder {
            guard let entry = managedById[childId], entry.depth <= 1 else { continue }
            if let existingCallId = managedInsightIdByChildId[childId], existingCallId != childId {
                continue
            }
            let title = normalizeSubagentName(entry.title)
            if let maybeIdx = launchesByTitle[title], maybeIdx != nil {
                cardsByTitle[title] = cardsByTitle[title] == nil ? childId : .some(nil)
            }
        }

        var reconciledInsightIndices = Set<Int>()
        for (title, maybeChildId) in cardsByTitle {
            guard let childId = maybeChildId,
                  let maybeIdx = launchesByTitle[title],
                  let launchIdx = maybeIdx else {
                continue
            }
            reconciledInsightIndices.insert(launchIdx)
            let launchId = insights[launchIdx].id
            managedInsightIdByChildId[childId] = launchId
            if !launchId.isEmpty {
                claimedCallIds.insert(launchId)
            }
        }

        var runningCount = 0
        var awaitingCount = 0
        var firstAwaiting: OrbitStageActiveSubagentTarget? = nil
        var firstRunning: OrbitStageActiveSubagentTarget? = nil
        var consumedProviderIds = Set<String>()

        // 1. Managed descendants (priority for direct navigation)
        for childId in managedOrder {
            guard let entry = managedById[childId] else { continue }
            if entry.isAwaitingPermission {
                awaitingCount += 1
                if firstAwaiting == nil {
                    firstAwaiting = .managed(
                        hostId: entry.hostId,
                        agentId: entry.agentId,
                        title: entry.title,
                        fallbackPrompt: entry.fallbackPrompt
                    )
                }
            } else if entry.isRunning {
                runningCount += 1
                if firstRunning == nil {
                    firstRunning = .managed(
                        hostId: entry.hostId,
                        agentId: entry.agentId,
                        title: entry.title,
                        fallbackPrompt: entry.fallbackPrompt
                    )
                }
            }
        }

        // 2. Insights linked to provider subagents or unconsumed standalone insight entries
        for (idx, sa) in insights.enumerated() {
            if reconciledInsightIndices.contains(idx) { continue }
            if let childId = sa.childAgentId, !childId.isEmpty,
               archivedManagedIds.contains(childId) || managedById[childId] != nil {
                continue
            }
            if (sa.childAgentId ?? "").isEmpty,
               (sa.providerSubagentId ?? "").isEmpty,
               !sa.id.isEmpty,
               claimedCallIds.contains(sa.id) {
                continue
            }

            if let providerId = sa.providerSubagentId, !providerId.isEmpty,
               let providerSub = providerById[providerId] {
                consumedProviderIds.insert(providerId)
                guard !providerSub.isArchived else { continue }
                // Failed spawn tool call must not resurrect a stale `running` provider descriptor.
                if sa.isFailed && providerSub.isRunning {
                    continue
                }
                if providerSub.isRunning {
                    runningCount += 1
                    if firstRunning == nil {
                        let resolvedTitle = providerSub.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        firstRunning = .provider(
                            subagentId: providerSub.subagentId,
                            title: resolvedTitle.isEmpty ? sa.role : resolvedTitle,
                            fallbackPrompt: providerSub.subtitle
                        )
                    }
                }
                continue
            }

            let isActiveInsight: Bool = {
                if parentSettled && (sa.providerSubagentId ?? "").isEmpty && sa.isRunning {
                    return false
                }
                return sa.isRunning
            }()
            if isActiveInsight {
                runningCount += 1
            }
        }

        // 3. Unconsumed live provider-native subagents (freshly arrived before stage delta)
        for providerId in providerOrder where !consumedProviderIds.contains(providerId) {
            guard let providerSub = providerById[providerId],
                  !providerSub.isArchived,
                  providerSub.isRunning else {
                continue
            }
            runningCount += 1
            if firstRunning == nil {
                firstRunning = .provider(
                    subagentId: providerSub.subagentId,
                    title: providerSub.title,
                    fallbackPrompt: providerSub.subtitle
                )
            }
        }

        return OrbitStageActiveSubagentSummary(
            runningCount: runningCount,
            awaitingCount: awaitingCount,
            firstActive: firstAwaiting ?? firstRunning
        )
    }

    /// Reconciles authoritative live `hostDetail.conditionalTimers` with optimistic local
    /// cancellations stored on `OrbitIosStore.conditionalTimers` (same-host only).
    public static func reconcileArmedConditionalTimerCount(
        hostDetailTimers: [OrbitStageTimerRecord],
        localStoreTimers: [OrbitStageTimerRecord],
        hasHostDetail: Bool,
        agentId: String
    ) -> Int {
        guard !agentId.isEmpty else { return 0 }
        var seen = Set<String>()
        if hasHostDetail {
            let locallyResolved = Set(localStoreTimers.filter { !$0.isArmed }.map(\.id))
            for timer in hostDetailTimers where timer.agentId == agentId && timer.isArmed {
                if !locallyResolved.contains(timer.id) {
                    seen.insert(timer.id)
                }
            }
            return seen.count
        }
        for timer in localStoreTimers where timer.agentId == agentId && timer.isArmed {
            seen.insert(timer.id)
        }
        return seen.count
    }
}

// MARK: - Crash-Safe Numeric Conversions (No SIGTRAP on NaN / Inf / Overflow)

public enum OrbitNumericSafety {
    private static let maxClampedMsDouble = Double(Int64.max / 2)
    private static let maxClampedUInt64MsDouble = Double(UInt64.max / 2)
    private static let maxInt64SecondsForMs: UInt64 = UInt64(Int64.max / 1000)

    /// Safely converts floating-point seconds (e.g. LLM tool JSON or `Date.timeIntervalSince`)
    /// into clamped `Int64` milliseconds without trapping on `NaN`, `±Inf`, or out-of-range doubles.
    public static func clampedInt64Milliseconds(fromSeconds seconds: Double) -> Int64 {
        guard !seconds.isNaN else { return 0 }
        if seconds.isInfinite {
            return seconds > 0 ? (Int64.max / 2) : -(Int64.max / 2)
        }
        let scaled = (seconds * 1000.0).rounded()
        guard !scaled.isNaN else { return 0 }
        if scaled.isInfinite {
            return scaled > 0 ? (Int64.max / 2) : -(Int64.max / 2)
        }
        if scaled >= maxClampedMsDouble { return Int64.max / 2 }
        if scaled <= -maxClampedMsDouble { return -(Int64.max / 2) }
        return Int64(scaled)
    }

    /// Safely converts non-negative `UInt64` seconds into `Int64` milliseconds without integer multiplication overflow.
    public static func clampedInt64Milliseconds(fromUInt64Seconds seconds: UInt64) -> Int64 {
        let clamped = min(seconds, maxInt64SecondsForMs)
        return Int64(clamped) * 1000
    }

    /// Safely converts a `TimeInterval` (e.g. `Date().timeIntervalSince1970`) into non-negative `UInt64` milliseconds.
    public static func clampedUInt64Milliseconds(fromTimeInterval interval: TimeInterval) -> UInt64 {
        guard !interval.isNaN, interval > 0 else { return 0 }
        if interval.isInfinite { return UInt64.max / 2 }
        let scaled = interval * 1000.0
        guard !scaled.isNaN, scaled > 0 else { return 0 }
        if scaled.isInfinite || scaled >= maxClampedUInt64MsDouble { return UInt64.max / 2 }
        return UInt64(scaled)
    }

    /// Safely converts a delay in seconds into `UInt64` nanoseconds for `Task.sleep(nanoseconds:)`.
    public static func clampedNanoseconds(fromSeconds seconds: TimeInterval, maxSeconds: TimeInterval = 3600) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let bounded = min(seconds, maxSeconds)
        return UInt64((bounded * 1_000_000_000.0).rounded())
    }

    /// Saturating `UInt32` addition that never traps on overflow.
    public static func saturatingAdd(_ lhs: UInt32, _ rhs: UInt32) -> UInt32 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt32.max : sum
    }

    /// Returns a finite, non-negative `CGFloat` width/height, collapsing `NaN`, `±Inf`, or negatives to `0`.
    public static func finiteNonNegative(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 0
    }
}
