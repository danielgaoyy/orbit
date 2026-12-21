import AppKit
import Foundation
import SwiftUI
import UserNotifications

@MainActor
private let orbitSettingsChimePreviewPlayer = OrbitMacNotificationController()

// MARK: - General Settings: Desktop Notifications & Quiet Hours (Tauri Parity)

struct OrbitMacSettingsGeneralNotificationsAndPushSections: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    let highlightedSettingId: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var osNotifStatus: String = ""
    @State private var osNotifAuthStatus: UNAuthorizationStatus = .notDetermined
    @State private var isRequestingOsNotifPermission: Bool = false

    private var effectiveHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    var body: some View {
        let _ = l10n.revision

        notificationsAndQuietHoursSection
            .task(id: isSettingsVisible) {
                guard isSettingsVisible else { return }
                await refreshNotificationAuthorizationStatus()
            }
    }

    // MARK: Desktop Notifications & Quiet Hours

    private var notificationsAndQuietHoursSection: some View {
        let notifPrefs = store.notifications.preferences
        let canUseUserNotifs = OrbitMacNotificationController.canUseUserNotifications

        return Section(OrbitL10n.tr("Notifications & Quiet Hours")) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("macOS Notification Permission"))
                        .fontWeight(.medium)
                    Text(osNotifStatus.isEmpty ? OrbitL10n.tr("Checking permission status…") : osNotifStatus)
                        .font(.caption)
                        .foregroundStyle(osNotifAuthStatus == .denied ? palette.warning : palette.fgMuted)
                }
                Spacer()
                if canUseUserNotifs && osNotifAuthStatus == .notDetermined {
                    Button {
                        Task { @MainActor in await requestNotificationPermission() }
                    } label: {
                        if isRequestingOsNotifPermission {
                            OrbitMacActivitySpinner(.inline)
                        } else {
                            Text(OrbitL10n.tr("Allow Notifications…"))
                        }
                    }
                    .controlSize(.small)
                    .disabled(isRequestingOsNotifPermission)
                } else if canUseUserNotifs && osNotifAuthStatus == .denied {
                    Button(OrbitL10n.tr("Open System Settings…")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
                Button(OrbitL10n.tr("Test Notification")) {
                    Task { @MainActor in await sendTestDesktopNotification() }
                }
                .controlSize(.small)
            }
            .orbitSettingsScrollAnchor("settings.desktopNotificationPermission", highlightedId: highlightedSettingId)

            Toggle(
                OrbitL10n.tr("Approval Required"),
                isOn: Binding(
                    get: { notifPrefs.notifyApproval },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyApproval = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsScrollAnchor("settings.notifyApproval", highlightedId: highlightedSettingId)

            Toggle(
                OrbitL10n.tr("Turn Completed"),
                isOn: Binding(
                    get: { notifPrefs.notifyTurnComplete },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyTurnComplete = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsScrollAnchor("settings.notifyTurnComplete", highlightedId: highlightedSettingId)

            Toggle(
                OrbitL10n.tr("Agent Error"),
                isOn: Binding(
                    get: { notifPrefs.notifyAgentError },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyAgentError = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsScrollAnchor("settings.notifyAgentError", highlightedId: highlightedSettingId)

            Toggle(
                OrbitL10n.tr("Goal Finished"),
                isOn: Binding(
                    get: { notifPrefs.notifyGoalFinished },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyGoalFinished = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsScrollAnchor("settings.notifyGoalFinished", highlightedId: highlightedSettingId)

            HStack(spacing: 10) {
                Toggle(
                    OrbitL10n.tr("Notification Sound"),
                    isOn: Binding(
                        get: { notifPrefs.soundEnabled },
                        set: { next in
                            var updated = notifPrefs
                            updated.soundEnabled = next
                            store.persistNotificationPreferences(updated)
                        }
                    )
                )
                Button(OrbitL10n.tr("Test Sound")) {
                    orbitSettingsChimePreviewPlayer.playTestChime(.default)
                }
                .controlSize(.small)
            }
            .orbitSettingsScrollAnchor("settings.notificationSoundTitle", highlightedId: highlightedSettingId)

            Toggle(
                OrbitL10n.tr("Quiet Hours (Do Not Disturb)"),
                isOn: Binding(
                    get: { notifPrefs.quietHours.enabled },
                    set: { next in
                        var updated = notifPrefs
                        updated.quietHours.enabled = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsScrollAnchor("settings.notifyQuietHours", highlightedId: highlightedSettingId)

            if notifPrefs.quietHours.enabled {
                HStack(spacing: 14) {
                    Picker(
                        OrbitL10n.tr("Start"),
                        selection: Binding(
                            get: { notifPrefs.quietHours.startHour },
                            set: { hour in
                                var updated = notifPrefs
                                updated.quietHours.startHour = hour
                                store.persistNotificationPreferences(updated)
                            }
                        )
                    ) {
                        ForEach(0..<24, id: \.self) { h in
                            Text(String(format: "%02d:00", h)).tag(h)
                        }
                    }

                    Picker(
                        OrbitL10n.tr("End"),
                        selection: Binding(
                            get: { notifPrefs.quietHours.endHour },
                            set: { hour in
                                var updated = notifPrefs
                                updated.quietHours.endHour = hour
                                store.persistNotificationPreferences(updated)
                            }
                        )
                    ) {
                        ForEach(0..<24, id: \.self) { h in
                            Text(String(format: "%02d:00", h)).tag(h)
                        }
                    }
                }
            }
        }
    }

    // MARK: Async Actions

    private func refreshNotificationAuthorizationStatus() async {
        guard OrbitMacNotificationController.canUseUserNotifications else {
            osNotifStatus = OrbitL10n.tr("Notifications activate when running from signed Orbit.app bundle")
            osNotifAuthStatus = .notDetermined
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        osNotifAuthStatus = settings.authorizationStatus
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            osNotifStatus = OrbitL10n.tr("Allowed")
        case .denied:
            osNotifStatus = OrbitL10n.tr("Denied in macOS System Settings")
        case .notDetermined:
            osNotifStatus = OrbitL10n.tr("Not yet requested")
        @unknown default:
            osNotifStatus = OrbitL10n.tr("Unknown")
        }
    }

    private func requestNotificationPermission() async {
        guard OrbitMacNotificationController.canUseUserNotifications else { return }
        isRequestingOsNotifPermission = true
        defer { isRequestingOsNotifPermission = false }
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
        await refreshNotificationAuthorizationStatus()
    }

    private func sendTestDesktopNotification() async {
        if OrbitMacNotificationController.canUseUserNotifications && osNotifAuthStatus == .notDetermined {
            await requestNotificationPermission()
        }
        let payload = OrbitMacNotificationPayload(
            trigger: .turnComplete,
            hostId: effectiveHostId ?? "local",
            agentId: nil,
            title: OrbitL10n.tr("Orbit Test Notification"),
            body: OrbitL10n.tr("Desktop alerts and notification chimes are active."),
            tag: "test-notification"
        )
        orbitSettingsChimePreviewPlayer.deliver(
            payload,
            preferences: store.notifications.preferences,
            forceEvenIfVisible: true
        )
        store.showToast(OrbitL10n.tr("Sent test notification"), style: .info)
        await refreshNotificationAuthorizationStatus()
    }
}
