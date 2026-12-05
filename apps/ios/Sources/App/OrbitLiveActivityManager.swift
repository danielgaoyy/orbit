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

    @Published public private(set) var isActivityActive: Bool = false
    @Published public private(set) var currentLiveActivityTokenHex: String? = nil

    public var onLiveActivityTokenUpdated: ((String) -> Void)?

    #if canImport(ActivityKit)
    private var tokenObservationTask: Task<Void, Never>?
    private var lastSyncedSession: OrbitLiveActivitySession?
    #endif

    private var submittedPresentation: OrbitLiveActivityPresentation?
    private var appliedPresentation: OrbitLiveActivityPresentation?
    private var lastPresentationTime: TimeInterval = -.infinity
    private var trailingPresentationTask: Task<Void, Never>?

    var lastPresentedSession: OrbitLiveActivitySession? {
        guard case let .session(session) = appliedPresentation else { return nil }
        return session
    }

    func submitPresentation(_ presentation: OrbitLiveActivityPresentation) {
        submittedPresentation = presentation
        if appliedPresentation == presentation {
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
            return
        }
        let running: Bool
        if case let .session(session) = presentation { running = session.isRunning } else { running = false }
        let elapsed = ProcessInfo.processInfo.systemUptime - lastPresentationTime
        if presentation == .disabled || running || elapsed >= 1 {
            trailingPresentationTask?.cancel()
            trailingPresentationTask = nil
            applyPresentation(presentation)
        } else if trailingPresentationTask == nil {
            trailingPresentationTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(max(0, 1 - elapsed) * 1_000_000_000)) }
                catch { return }
                guard let self else { return }
                self.trailingPresentationTask = nil
                if let latest = self.submittedPresentation, latest != self.appliedPresentation {
                    self.applyPresentation(latest)
                }
            }
        }
    }

    private func applyPresentation(_ presentation: OrbitLiveActivityPresentation) {
        appliedPresentation = presentation
        lastPresentationTime = ProcessInfo.processInfo.systemUptime
        switch presentation {
        case .disabled, .noSession:
            endAllActivities()
        case let .session(value):
            syncSessionState(
                enabled: true, hostId: value.hostId, hostName: value.hostName, agentId: value.agentId,
                agentTitle: value.agentTitle, providerLabel: value.providerLabel, statusLabel: value.statusLabel,
                isRunning: value.isRunning, pendingDecisionCount: value.pendingDecisionCount
            )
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
        pendingDecisionCount: Int
    ) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        guard enabled && ActivityAuthorizationInfo().areActivitiesEnabled else {
            endAllActivities()
            return
        }

        let shouldDisplay = isRunning || pendingDecisionCount > 0
        guard shouldDisplay else {
            endActivityGracefully(
                hostId: hostId,
                hostName: hostName,
                agentId: agentId,
                agentTitle: agentTitle,
                statusLabel: statusLabel
            )
            return
        }

        let eventKind = pendingDecisionCount > 0 ? "permission_required" : "running"
        let cleanTitle = agentTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Orbit Agent"
            : agentTitle
        let bodyText = pendingDecisionCount > 0
            ? (pendingDecisionCount == 1 ? "Decision waiting" : "\(pendingDecisionCount) decisions waiting")
            : statusLabel
        let deepLink = "orbit://open?host=\(hostId)&agent=\(agentId)"

        let session = OrbitLiveActivitySession(
            hostId: hostId, hostName: hostName, agentId: agentId, agentTitle: cleanTitle,
            providerLabel: providerLabel, statusLabel: statusLabel, isRunning: isRunning,
            pendingDecisionCount: pendingDecisionCount
        )
        if session == lastSyncedSession && isActivityActive { return }
        lastSyncedSession = session

        let contentState = OrbitAgentActivityAttributes.ContentState(
            eventKind: eventKind,
            hostId: hostId,
            agentId: agentId,
            title: "\(cleanTitle) · \(hostName)",
            body: bodyText,
            deepLink: deepLink,
            hostName: hostName,
            agentTitle: cleanTitle,
            statusLabel: statusLabel,
            isRunning: isRunning,
            pendingDecisionCount: pendingDecisionCount
        )

        let existingActivities = Activity<OrbitAgentActivityAttributes>.activities
        if let active = existingActivities.first(where: { $0.attributes.hostId == hostId && $0.attributes.agentId == agentId }) {
            isActivityActive = true
            observePushTokens(for: active)
            Task {
                await active.update(ActivityContent(state: contentState, staleDate: Date().addingTimeInterval(1800)))
            }
            return
        }

        // End stale activities for other sessions so Dynamic Island stays calm and singular.
        for stale in existingActivities {
            Task {
                await stale.end(nil, dismissalPolicy: .immediate)
            }
        }

        let attributes = OrbitAgentActivityAttributes(
            hostId: hostId,
            agentId: agentId,
            providerLabel: providerLabel,
            startedAt: Date()
        )
        do {
            let activity = try Activity<OrbitAgentActivityAttributes>.request(
                attributes: attributes,
                content: ActivityContent(state: contentState, staleDate: Date().addingTimeInterval(1800)),
                pushType: .token
            )
            isActivityActive = true
            observePushTokens(for: activity)
        } catch {
            isActivityActive = false
        }
        #endif
    }

    public func endAllActivities() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        tokenObservationTask?.cancel()
        tokenObservationTask = nil
        lastSyncedSession = nil
        isActivityActive = false
        for activity in Activity<OrbitAgentActivityAttributes>.activities {
            Task {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        #endif
    }

    #if canImport(ActivityKit)
    @available(iOS 16.2, *)
    private func endActivityGracefully(
        hostId: String,
        hostName: String,
        agentId: String,
        agentTitle: String,
        statusLabel: String
    ) {
        let activities = Activity<OrbitAgentActivityAttributes>.activities
        guard !activities.isEmpty else {
            isActivityActive = false
            return
        }
        let matching = activities.filter { $0.attributes.hostId == hostId && $0.attributes.agentId == agentId }
        for stale in activities where !matching.contains(where: { $0.id == stale.id }) {
            Task { await stale.end(nil, dismissalPolicy: .immediate) }
        }
        let finalState = OrbitAgentActivityAttributes.ContentState(
            eventKind: "turn_completed",
            hostId: hostId,
            agentId: agentId,
            title: "\(agentTitle) · \(hostName)",
            body: statusLabel,
            deepLink: "orbit://open?host=\(hostId)&agent=\(agentId)",
            hostName: hostName,
            agentTitle: agentTitle,
            statusLabel: statusLabel,
            isRunning: false,
            pendingDecisionCount: 0
        )
        lastSyncedSession = nil
        isActivityActive = false
        for activity in matching {
            Task {
                await activity.end(
                    ActivityContent(state: finalState, staleDate: nil),
                    dismissalPolicy: .after(Date().addingTimeInterval(120))
                )
            }
        }
    }

    @available(iOS 16.2, *)
    private func observePushTokens(for activity: Activity<OrbitAgentActivityAttributes>) {
        tokenObservationTask?.cancel()
        tokenObservationTask = Task { [weak self] in
            for await tokenData in activity.pushTokenUpdates {
                let hex = tokenData.map { String(format: "%02x", $0) }.joined()
                guard !hex.isEmpty else { continue }
                await MainActor.run {
                    guard let self else { return }
                    if self.currentLiveActivityTokenHex != hex {
                        self.currentLiveActivityTokenHex = hex
                        self.onLiveActivityTokenUpdated?(hex)
                    }
                }
            }
        }
    }
    #endif
}
