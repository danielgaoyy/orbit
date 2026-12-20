import Foundation
import UIKit
#if canImport(ActivityKit)
import ActivityKit
#endif

struct OrbitLiveActivitySession: Equatable {
    let hostId: String
    let hostName: String
    let agentId: String
    let agentTitle: String
    let providerLabel: String
    let statusLabel: String
    let isRunning: Bool
    let pendingDecisionCount: Int
    var turnStartedAtMs: Int64? = nil
}

enum OrbitLiveActivityPresentation: Equatable {
    case disabled
    case noSession
    case session(OrbitLiveActivitySession)
}

/// Manages the ActivityKit Live Activity lifecycle and observes remote APNs push token updates
/// so Orbit daemons can update the Lock Screen and Dynamic Island even while the app is backgrounded.
@MainActor
public final class OrbitLiveActivityManager: ObservableObject {
    public static let shared = OrbitLiveActivityManager()

    private static let minimumUpdateInterval: TimeInterval = 1.0
    private static let staleTimeoutSeconds: TimeInterval = 1800
    private static let gracefulDismissalSeconds: TimeInterval = 120

    @Published public private(set) var isActivityActive: Bool = false
    @Published public private(set) var currentLiveActivityTokenHex: String? = nil

    public var onLiveActivityTokenUpdated: ((String) -> Void)?

    #if canImport(ActivityKit)
    private enum PendingMutation: Equatable {
        case endAll(sourcePresentation: OrbitLiveActivityPresentation?)
        case parkForBackground(statusLabel: String?, sourcePresentation: OrbitLiveActivityPresentation?)
        case sync(session: OrbitLiveActivitySession, enabled: Bool, sourcePresentation: OrbitLiveActivityPresentation?)
    }

    private var observedActivityId: String?
    private var tokenObservationTask: Task<Void, Never>?
    private var stateObservationTask: Task<Void, Never>?
    private var mutationTask: Task<Void, Never>?
    private var pendingMutation: PendingMutation?
    private var lastSyncedSession: OrbitLiveActivitySession?
    private var backgroundFlushTaskId: UIBackgroundTaskIdentifier = .invalid
    #endif

    private var submittedPresentation: OrbitLiveActivityPresentation?
    private var lastAttemptedPresentation: OrbitLiveActivityPresentation?
    private var appliedPresentation: OrbitLiveActivityPresentation?
    private var lastPresentationTime: TimeInterval = -.infinity
    private var trailingPresentationTask: Task<Void, Never>?
    private var pendingGraceEndTask: Task<Void, Never>?

    var lastPresentedSession: OrbitLiveActivitySession? {
        guard case let .session(session) = appliedPresentation else { return nil }
        return session
    }

    func submitPresentation(_ presentation: OrbitLiveActivityPresentation) {
        submittedPresentation = presentation
        // Cancel any pending graceful-end hold as soon as an active running/awaiting session arrives
        // or Live Activities are explicitly disabled — BEFORE the `appliedPresentation == presentation`
        // early return so an active session returning to the same presentation never gets ended by
        // a stale grace timer.
        if case let .session(session) = presentation, session.isRunning || session.pendingDecisionCount > 0 {
            pendingGraceEndTask?.cancel()
            pendingGraceEndTask = nil
        } else if presentation == .disabled {
            pendingGraceEndTask?.cancel()
            pendingGraceEndTask = nil
        }

        #if canImport(ActivityKit)
        let hasPendingMutation = (pendingMutation != nil)
        #else
        let hasPendingMutation = false
        #endif
        if appliedPresentation == presentation && !hasPendingMutation {
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
            return
        }

        let elapsed = ProcessInfo.processInfo.systemUptime - lastPresentationTime

        // Hold brief inter-turn / subagent-callback pauses before tearing down an active Live Activity,
        // preventing repeated `end` -> `Activity.request("Working")` Dynamic Island popups.
        if isActivityActive,
           presentation != .disabled,
           !Self.isPresentationActivelyDisplaying(presentation) {
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
            scheduleGracefulEndHold(for: presentation)
            return
        }

        if shouldBypassThrottle(for: presentation) || elapsed >= Self.minimumUpdateInterval {
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
            applyPresentation(presentation)
        } else if trailingPresentationTask == nil {
            let delaySeconds = max(0, Self.minimumUpdateInterval - elapsed)
            trailingPresentationTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: OrbitNumericSafety.clampedNanoseconds(fromSeconds: delaySeconds))
                } catch {
                    return
                }
                guard let self else { return }
                self.trailingPresentationTask = nil
                if let latest = self.submittedPresentation, latest != self.appliedPresentation {
                    self.applyPresentation(latest)
                }
            }
        }
    }

    private static func isPresentationActivelyDisplaying(_ presentation: OrbitLiveActivityPresentation) -> Bool {
        guard case let .session(session) = presentation else { return false }
        return session.isRunning || session.pendingDecisionCount > 0
    }

    private func scheduleGracefulEndHold(for presentation: OrbitLiveActivityPresentation) {
        guard pendingGraceEndTask == nil else { return }
        pendingGraceEndTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: OrbitNumericSafety.clampedNanoseconds(
                        fromSeconds: OrbitLiveActivityStabilityLogic.graceEndSeconds
                    )
                )
            } catch {
                return
            }
            guard let self else { return }
            self.pendingGraceEndTask = nil
            let latest = self.submittedPresentation ?? presentation
            guard latest != self.appliedPresentation else { return }
            self.applyPresentation(latest)
        }
    }

    /// Immediately flushes any throttled Live Activity presentation before the app suspends in the background.
    /// During the 4s inter-turn `pendingGraceEndTask` window, transitions the active Live Activity's
    /// `ContentState` cleanly in-place instead of ending it so the APNs Live Activity push token stays alive
    /// while the device is locked.
    public func flushPendingPresentationForBackground() {
        trailingPresentationTask?.cancel()
        trailingPresentationTask = nil
        let wasInInterTurnGraceHold = (pendingGraceEndTask != nil)
        pendingGraceEndTask?.cancel()
        pendingGraceEndTask = nil

        if let latest = submittedPresentation, latest != appliedPresentation {
            if wasInInterTurnGraceHold,
               isActivityActive,
               latest != .disabled,
               !Self.isPresentationActivelyDisplaying(latest) {
                #if canImport(ActivityKit)
                if #available(iOS 16.2, *) {
                    let idleStatus: String? = {
                        if case let .session(s) = latest, !s.statusLabel.isEmpty {
                            return s.statusLabel
                        }
                        return nil
                    }()
                    enqueueMutation(.parkForBackground(statusLabel: idleStatus, sourcePresentation: latest))
                }
                #endif
            } else {
                applyPresentation(latest)
            }
        }
        #if canImport(ActivityKit)
        guard let activeMutationTask = mutationTask else { return }
        endBackgroundFlushTaskIfNeeded()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "OrbitLiveActivityFlush") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundFlushTaskIfNeeded()
            }
        }
        guard taskId != .invalid else { return }
        backgroundFlushTaskId = taskId
        Task { @MainActor [weak self] in
            await activeMutationTask.value
            self?.endBackgroundFlushTaskIfNeeded()
        }
        #endif
    }

    /// Reconciles local observation and presentation state with ActivityKit when returning to the foreground.
    public func refreshOnForeground() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        endBackgroundFlushTaskIfNeeded()
        let liveActivities = Activity<OrbitAgentActivityAttributes>.activities.filter {
            isLiveActivityState($0.activityState)
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            if isActivityActive || !liveActivities.isEmpty || observedActivityId != nil {
                stopObservingActivity()
                lastSyncedSession = nil
                isActivityActive = false
                enqueueMutation(.endAll(sourcePresentation: submittedPresentation == .disabled ? .disabled : nil))
            }
            appliedPresentation = (submittedPresentation == .disabled) ? .disabled : nil
            return
        }

        if liveActivities.isEmpty {
            stopObservingActivity()
            isActivityActive = false
            lastSyncedSession = nil
            if case let .session(session) = submittedPresentation,
               session.isRunning || session.pendingDecisionCount > 0 {
                appliedPresentation = nil
                trailingPresentationTask?.cancel()
                trailingPresentationTask = nil
                applyPresentation(.session(session))
            }
            return
        }

        if let observedId = observedActivityId,
           liveActivities.contains(where: { $0.id == observedId }) {
            isActivityActive = true
        } else if let primary = liveActivities.first {
            isActivityActive = true
            observeActivityLifecycleIfNeeded(for: primary)
        }

        if let latest = submittedPresentation, latest != appliedPresentation {
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
            applyPresentation(latest)
        }
        #endif
    }

    private func shouldBypassThrottle(for next: OrbitLiveActivityPresentation) -> Bool {
        let prev = appliedPresentation ?? lastAttemptedPresentation
        let prevWasActive: Bool
        let prevPendingCount: Int
        if case let .session(s) = prev {
            prevWasActive = s.isRunning || s.pendingDecisionCount > 0
            prevPendingCount = s.pendingDecisionCount
        } else {
            prevWasActive = false
            prevPendingCount = 0
        }
        let nextIsActive: Bool
        let nextPendingCount: Int
        if case let .session(s) = next {
            nextIsActive = s.isRunning || s.pendingDecisionCount > 0
            nextPendingCount = s.pendingDecisionCount
        } else {
            nextIsActive = false
            nextPendingCount = 0
        }
        return OrbitLiveActivityStabilityLogic.shouldBypassThrottle(
            prevWasActive: prevWasActive,
            prevPendingCount: prevPendingCount,
            nextIsDisabled: next == .disabled,
            nextIsActive: nextIsActive,
            nextPendingCount: nextPendingCount
        )
    }

    private func applyPresentation(_ presentation: OrbitLiveActivityPresentation) {
        lastAttemptedPresentation = presentation
        lastPresentationTime = ProcessInfo.processInfo.systemUptime
        switch presentation {
        case .disabled, .noSession:
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
            #if canImport(ActivityKit)
            guard #available(iOS 16.2, *) else {
                appliedPresentation = presentation
                return
            }
            stopObservingActivity()
            lastSyncedSession = nil
            isActivityActive = false
            enqueueMutation(.endAll(sourcePresentation: presentation))
            #else
            appliedPresentation = presentation
            #endif
        case let .session(value):
            #if canImport(ActivityKit)
            guard #available(iOS 16.2, *) else { return }
            enqueueMutation(.sync(session: value, enabled: true, sourcePresentation: presentation))
            #endif
        }
    }

    private init() {}

    public var areActivitiesSupportedAndEnabled: Bool {
        #if canImport(ActivityKit)
        if #available(iOS 16.2, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        #endif
        return false
    }

    public func syncSessionState(
        enabled: Bool,
        hostId: String,
        hostName: String,
        agentId: String,
        agentTitle: String,
        providerLabel: String,
        statusLabel: String,
        isRunning: Bool,
        pendingDecisionCount: Int,
        turnStartedAtMs: Int64? = nil
    ) {
        trailingPresentationTask?.cancel()
        trailingPresentationTask = nil
        pendingGraceEndTask?.cancel()
        pendingGraceEndTask = nil
        let presentation: OrbitLiveActivityPresentation
        if enabled {
            presentation = .session(
                OrbitLiveActivitySession(
                    hostId: hostId,
                    hostName: hostName,
                    agentId: agentId,
                    agentTitle: agentTitle,
                    providerLabel: providerLabel,
                    statusLabel: statusLabel,
                    isRunning: isRunning,
                    pendingDecisionCount: pendingDecisionCount,
                    turnStartedAtMs: turnStartedAtMs
                )
            )
        } else {
            presentation = .disabled
        }
        submittedPresentation = presentation
        applyPresentation(presentation)
    }

    public func endAllActivities() {
        trailingPresentationTask?.cancel()
        trailingPresentationTask = nil
        pendingGraceEndTask?.cancel()
        pendingGraceEndTask = nil
        submittedPresentation = nil
        lastAttemptedPresentation = nil
        appliedPresentation = nil
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        stopObservingActivity()
        lastSyncedSession = nil
        isActivityActive = false
        enqueueMutation(.endAll(sourcePresentation: nil))
        #endif
    }

    private func cleanAgentTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? OrbitL10n.tr("Orbit Agent") : trimmed
    }

    private func cleanHostName(_ raw: String, fallbackHostId: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallbackHostId }
        let compacted = OrbitHostLabelLogic.compactLabel(displayName: trimmed)
        return compacted.isEmpty ? fallbackHostId : compacted
    }

    private func formattedActivityTitle(agentTitle: String, hostName: String) -> String {
        hostName.isEmpty ? agentTitle : "\(agentTitle) · \(hostName)"
    }

    #if canImport(ActivityKit)
    @available(iOS 16.2, *)
    private func enqueueMutation(_ mutation: PendingMutation) {
        pendingMutation = mutation
        guard mutationTask == nil else { return }
        mutationTask = Task { @MainActor [weak self] in
            await self?.drainPendingMutations()
        }
    }

    @available(iOS 16.2, *)
    private func drainPendingMutations() async {
        while let next = pendingMutation {
            pendingMutation = nil
            await executeMutation(next)
        }
        mutationTask = nil
        endBackgroundFlushTaskIfNeeded()
    }

    @available(iOS 16.2, *)
    private func executeMutation(_ mutation: PendingMutation) async {
        switch mutation {
        case let .endAll(sourcePresentation):
            await endAllActivitiesSerialized(sourcePresentation: sourcePresentation)
        case let .parkForBackground(statusLabel, sourcePresentation):
            await parkActivityForBackgroundSerialized(
                statusLabel: statusLabel,
                sourcePresentation: sourcePresentation
            )
        case let .sync(rawSession, enabled, sourcePresentation):
            await syncSessionStateSerialized(
                rawSession: rawSession,
                enabled: enabled,
                sourcePresentation: sourcePresentation
            )
        }
    }

    @available(iOS 16.2, *)
    private func parkActivityForBackgroundSerialized(
        statusLabel: String?,
        sourcePresentation: OrbitLiveActivityPresentation?
    ) async {
        let existingActivities = Activity<OrbitAgentActivityAttributes>.activities.filter {
            isLiveActivityState($0.activityState)
        }
        guard let active = existingActivities.first(where: { $0.id == observedActivityId }) ?? existingActivities.first else {
            isActivityActive = false
            lastSyncedSession = nil
            return
        }
        for duplicate in existingActivities where duplicate.id != active.id {
            await duplicate.end(nil, dismissalPolicy: .immediate)
        }
        guard pendingMutation == nil else { return }
        observeActivityLifecycleIfNeeded(for: active)
        let prevState = active.content.state
        let resolvedStatus = (statusLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? statusLabel!
            : OrbitL10n.tr("Idle")
        let parkedState = OrbitAgentActivityAttributes.ContentState(
            eventKind: "turn_completed",
            hostId: prevState.hostId,
            agentId: prevState.agentId,
            title: prevState.title,
            body: resolvedStatus,
            deepLink: prevState.deepLink,
            hostName: prevState.hostName,
            agentTitle: prevState.agentTitle,
            statusLabel: resolvedStatus,
            isRunning: false,
            pendingDecisionCount: 0
        )
        await active.update(
            ActivityContent(
                state: parkedState,
                staleDate: Date().addingTimeInterval(Self.staleTimeoutSeconds)
            )
        )
        guard pendingMutation == nil else { return }
        if isLiveActivityState(active.activityState) {
            isActivityActive = true
            if let prev = lastSyncedSession {
                lastSyncedSession = OrbitLiveActivitySession(
                    hostId: prev.hostId,
                    hostName: prev.hostName,
                    agentId: prev.agentId,
                    agentTitle: prev.agentTitle,
                    providerLabel: prev.providerLabel,
                    statusLabel: resolvedStatus,
                    isRunning: false,
                    pendingDecisionCount: 0,
                    turnStartedAtMs: prev.turnStartedAtMs
                )
            }
            if let sourcePresentation {
                appliedPresentation = sourcePresentation
            }
        } else {
            handleObservedActivityEnded(activityId: active.id)
        }
    }

    @available(iOS 16.2, *)
    private func endAllActivitiesSerialized(sourcePresentation: OrbitLiveActivityPresentation?) async {
        stopObservingActivity()
        lastSyncedSession = nil
        isActivityActive = false
        let activities = Activity<OrbitAgentActivityAttributes>.activities
        for activity in activities where isLiveActivityState(activity.activityState) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        guard pendingMutation == nil else { return }
        if let sourcePresentation,
           submittedPresentation == nil || submittedPresentation == sourcePresentation {
            appliedPresentation = sourcePresentation
        }
    }

    @available(iOS 16.2, *)
    private func syncSessionStateSerialized(
        rawSession: OrbitLiveActivitySession,
        enabled: Bool,
        sourcePresentation: OrbitLiveActivityPresentation?
    ) async {
        guard enabled else {
            await endAllActivitiesSerialized(sourcePresentation: sourcePresentation)
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            await endAllActivitiesSerialized(sourcePresentation: nil)
            if pendingMutation == nil {
                appliedPresentation = nil
            }
            return
        }

        let cleanTitle = cleanAgentTitle(rawSession.agentTitle)
        let cleanHost = cleanHostName(rawSession.hostName, fallbackHostId: rawSession.hostId)
        let shouldDisplay = rawSession.isRunning || rawSession.pendingDecisionCount > 0
        guard shouldDisplay else {
            await endActivityGracefully(
                hostId: rawSession.hostId,
                hostName: cleanHost,
                agentId: rawSession.agentId,
                agentTitle: cleanTitle,
                statusLabel: rawSession.statusLabel,
                sourcePresentation: sourcePresentation
            )
            return
        }

        let eventKind = rawSession.pendingDecisionCount > 0 ? "permission_required" : "running"
        let bodyText: String
        if rawSession.pendingDecisionCount > 0 {
            bodyText = rawSession.pendingDecisionCount == 1
                ? OrbitL10n.tr("Decision waiting")
                : OrbitL10n.fmt("%d decisions waiting", rawSession.pendingDecisionCount)
        } else {
            bodyText = rawSession.statusLabel
        }
        let deepLink = OrbitAgentActivityAttributes.ContentState.deepLink(
            hostId: rawSession.hostId,
            agentId: rawSession.agentId
        )

        let normalizedSession = OrbitLiveActivitySession(
            hostId: rawSession.hostId,
            hostName: cleanHost,
            agentId: rawSession.agentId,
            agentTitle: cleanTitle,
            providerLabel: rawSession.providerLabel,
            statusLabel: rawSession.statusLabel,
            isRunning: rawSession.isRunning,
            pendingDecisionCount: rawSession.pendingDecisionCount,
            turnStartedAtMs: rawSession.turnStartedAtMs
        )

        let existingActivities = Activity<OrbitAgentActivityAttributes>.activities.filter {
            isLiveActivityState($0.activityState)
        }
        let matchingActive = existingActivities.first {
            $0.attributes.hostId == rawSession.hostId && $0.attributes.agentId == rawSession.agentId
        }

        if let active = matchingActive, normalizedSession == lastSyncedSession && isActivityActive {
            observeActivityLifecycleIfNeeded(for: active)
            if let sourcePresentation {
                appliedPresentation = sourcePresentation
            }
            return
        }

        let contentState = OrbitAgentActivityAttributes.ContentState(
            eventKind: eventKind,
            hostId: rawSession.hostId,
            agentId: rawSession.agentId,
            title: formattedActivityTitle(agentTitle: cleanTitle, hostName: cleanHost),
            body: bodyText,
            deepLink: deepLink,
            hostName: cleanHost,
            agentTitle: cleanTitle,
            statusLabel: rawSession.statusLabel,
            isRunning: rawSession.isRunning,
            pendingDecisionCount: rawSession.pendingDecisionCount
        )

        if let active = matchingActive {
            for duplicate in existingActivities where duplicate.id != active.id {
                await duplicate.end(nil, dismissalPolicy: .immediate)
            }
            guard pendingMutation == nil else { return }
            isActivityActive = true
            observeActivityLifecycleIfNeeded(for: active)
            await active.update(
                ActivityContent(
                    state: contentState,
                    staleDate: Date().addingTimeInterval(Self.staleTimeoutSeconds)
                )
            )
            guard pendingMutation == nil else { return }
            guard isLiveActivityState(active.activityState) else {
                handleObservedActivityEnded(activityId: active.id)
                return
            }
            lastSyncedSession = normalizedSession
            if let sourcePresentation {
                appliedPresentation = sourcePresentation
            }
            return
        }

        // End stale activities for other sessions first so Dynamic Island stays calm and singular.
        if !existingActivities.isEmpty {
            stopObservingActivity()
            for stale in existingActivities {
                await stale.end(nil, dismissalPolicy: .immediate)
            }
        }
        guard pendingMutation == nil else { return }

        let nowDate = Date()
        let resolvedStartedAt: Date = {
            if let startedMs = rawSession.turnStartedAtMs, startedMs > 0 {
                let candidate = Date(timeIntervalSince1970: TimeInterval(startedMs) / 1000.0)
                if candidate <= nowDate {
                    return candidate
                }
            }
            return nowDate
        }()
        let attributes = OrbitAgentActivityAttributes(
            hostId: rawSession.hostId,
            agentId: rawSession.agentId,
            providerLabel: rawSession.providerLabel,
            startedAt: resolvedStartedAt
        )
        do {
            let activity = try Activity<OrbitAgentActivityAttributes>.request(
                attributes: attributes,
                content: ActivityContent(
                    state: contentState,
                    staleDate: Date().addingTimeInterval(Self.staleTimeoutSeconds)
                ),
                pushType: .token
            )
            isActivityActive = true
            lastSyncedSession = normalizedSession
            if let sourcePresentation {
                appliedPresentation = sourcePresentation
            }
            observeActivityLifecycleIfNeeded(for: activity)
        } catch {
            stopObservingActivity()
            isActivityActive = false
            lastSyncedSession = nil
            appliedPresentation = nil
        }
    }

    @available(iOS 16.2, *)
    private func endActivityGracefully(
        hostId: String,
        hostName: String,
        agentId: String,
        agentTitle: String,
        statusLabel: String,
        sourcePresentation: OrbitLiveActivityPresentation?
    ) async {
        stopObservingActivity()
        if submittedPresentation == nil || submittedPresentation == sourcePresentation {
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
        }
        lastSyncedSession = nil
        isActivityActive = false

        let activities = Activity<OrbitAgentActivityAttributes>.activities.filter {
            isLiveActivityState($0.activityState)
        }
        guard !activities.isEmpty else {
            if pendingMutation == nil, let sourcePresentation {
                appliedPresentation = sourcePresentation
            }
            return
        }

        let cleanTitle = cleanAgentTitle(agentTitle)
        let cleanHost = cleanHostName(hostName, fallbackHostId: hostId)
        let matching = activities.filter { $0.attributes.hostId == hostId && $0.attributes.agentId == agentId }
        for stale in activities where !matching.contains(where: { $0.id == stale.id }) {
            await stale.end(nil, dismissalPolicy: .immediate)
        }

        let finalState = OrbitAgentActivityAttributes.ContentState(
            eventKind: "turn_completed",
            hostId: hostId,
            agentId: agentId,
            title: formattedActivityTitle(agentTitle: cleanTitle, hostName: cleanHost),
            body: statusLabel,
            deepLink: OrbitAgentActivityAttributes.ContentState.deepLink(hostId: hostId, agentId: agentId),
            hostName: cleanHost,
            agentTitle: cleanTitle,
            statusLabel: statusLabel,
            isRunning: false,
            pendingDecisionCount: 0
        )
        for activity in matching {
            await activity.end(
                ActivityContent(state: finalState, staleDate: nil),
                dismissalPolicy: .after(Date().addingTimeInterval(Self.gracefulDismissalSeconds))
            )
        }
        if pendingMutation == nil,
           let sourcePresentation,
           submittedPresentation == nil || submittedPresentation == sourcePresentation {
            appliedPresentation = sourcePresentation
        }
    }

    @available(iOS 16.2, *)
    private func observeActivityLifecycleIfNeeded(for activity: Activity<OrbitAgentActivityAttributes>) {
        let activityId = activity.id
        guard observedActivityId != activityId else { return }
        stopObservingActivity()
        observedActivityId = activityId

        if let existingToken = activity.pushToken {
            publishPushTokenIfChanged(existingToken)
        }

        tokenObservationTask = Task { @MainActor [weak self] in
            for await tokenData in activity.pushTokenUpdates {
                guard !Task.isCancelled else { return }
                guard let self, self.observedActivityId == activityId else { return }
                self.publishPushTokenIfChanged(tokenData)
            }
        }

        stateObservationTask = Task { @MainActor [weak self] in
            for await state in activity.activityStateUpdates {
                guard !Task.isCancelled else { return }
                guard state == .dismissed || state == .ended else { continue }
                guard let self, self.observedActivityId == activityId else { return }
                self.handleObservedActivityEnded(activityId: activityId)
                return
            }
        }
    }

    @available(iOS 16.2, *)
    private func handleObservedActivityEnded(activityId: String) {
        if observedActivityId == activityId {
            stopObservingActivity()
        }
        let hasOtherLive = Activity<OrbitAgentActivityAttributes>.activities.contains {
            $0.id != activityId && isLiveActivityState($0.activityState)
        }
        if !hasOtherLive {
            isActivityActive = false
            lastSyncedSession = nil
            lastAttemptedPresentation = nil
            appliedPresentation = nil
        }
    }

    private func stopObservingActivity() {
        tokenObservationTask?.cancel()
        tokenObservationTask = nil
        stateObservationTask?.cancel()
        stateObservationTask = nil
        observedActivityId = nil
        currentLiveActivityTokenHex = nil
    }

    private func publishPushTokenIfChanged(_ tokenData: Data) {
        let hex = tokenData.map { String(format: "%02x", $0) }.joined()
        guard !hex.isEmpty, currentLiveActivityTokenHex != hex else { return }
        currentLiveActivityTokenHex = hex
        onLiveActivityTokenUpdated?(hex)
    }

    @available(iOS 16.2, *)
    private func isLiveActivityState(_ state: ActivityState) -> Bool {
        switch state {
        case .ended, .dismissed:
            return false
        default:
            return true
        }
    }

    private func endBackgroundFlushTaskIfNeeded() {
        guard backgroundFlushTaskId != .invalid else { return }
        let taskId = backgroundFlushTaskId
        backgroundFlushTaskId = .invalid
        UIApplication.shared.endBackgroundTask(taskId)
    }
    #endif
}
