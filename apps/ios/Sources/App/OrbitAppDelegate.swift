import Foundation
import UIKit
import UserNotifications

/// Bridges APNs device token registration and zero-knowledge notification tap deep links into `OrbitIosStore`.
public final class OrbitAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor
    public weak var store: OrbitIosStore? {
        didSet {
            flushPendingEventsIfReady()
        }
    }

    @MainActor
    private var pendingDeviceTokenHex: String?

    @MainActor
    private var pendingNotificationActions: [OrbitDeepLinkAction] = []

    public func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        // Silently refresh APNs token if user already granted notification permission.
        refreshRemoteNotificationRegistrationIfAuthorized()
        return true
    }

    /// Re-registers with APNs when notification authorization is already granted so rotated tokens stay fresh.
    public func refreshRemoteNotificationRegistrationIfAuthorized() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
                || settings.authorizationStatus == .ephemeral else {
                return
            }
            Task { @MainActor in
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    /// Replays queued APNs token registration and push notification taps once `store.isCoreReady` is true.
    @MainActor
    public func flushIfReady() {
        flushPendingEventsIfReady()
    }

    public func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        guard !hex.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingDeviceTokenHex = hex
            self.flushPendingEventsIfReady()
        }
    }

    public func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            self?.store?.handleApnsRegistrationError(error)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let action = OrbitPushDeepLinkLogic.parseNotificationUserInfo(notification.request.content.userInfo)
        Task { @MainActor [weak self] in
            if let store = self?.store,
               UIApplication.shared.applicationState == .active,
               !store.isDraftNewSession,
               !store.isShellModalPresented,
               case let .openSession(hostId, agentId) = action,
               let agentId,
               !agentId.isEmpty,
               store.selectedHostId == hostId,
               store.selectedAgentId == agentId {
                completionHandler([])
                return
            }
            completionHandler([.banner, .list, .sound, .badge])
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let action = OrbitPushDeepLinkLogic.parseNotificationUserInfo(response.notification.request.content.userInfo)
        Task { @MainActor [weak self] in
            defer { completionHandler() }
            guard let self, let action else { return }
            if self.pendingNotificationActions.last != action {
                self.pendingNotificationActions.append(action)
            }
            self.flushPendingEventsIfReady()
        }
    }

    @MainActor
    private func flushPendingEventsIfReady() {
        guard let store, store.isCoreReady else { return }
        if let token = pendingDeviceTokenHex {
            pendingDeviceTokenHex = nil
            store.handleApnsDeviceToken(token)
        }
        if !pendingNotificationActions.isEmpty {
            let actions = pendingNotificationActions
            pendingNotificationActions.removeAll()
            for action in actions {
                dispatchNotificationAction(action, to: store)
            }
        }
    }

    @MainActor
    private func dispatchNotificationAction(_ action: OrbitDeepLinkAction, to store: OrbitIosStore) {
        switch action {
        case let .openSession(hostId, agentId):
            store.navigateToSessionFromDeepLink(hostId: hostId, agentId: agentId)
        case let .pairHost(uri):
            _ = store.handleScannedOrPastedUri(uri)
        case let .syncLogin(uri):
            _ = store.handleScannedOrPastedUri(uri)
        }
    }
}
