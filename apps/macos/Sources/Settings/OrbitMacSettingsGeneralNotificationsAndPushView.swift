import AppKit
import Foundation
import SwiftUI
import UserNotifications

@MainActor
private let orbitSettingsChimePreviewPlayer = OrbitMacNotificationController()

// MARK: - General Settings: Desktop Notifications, Quiet Hours & Full Mobile Push Preferences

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

    @State private var pushSnapshot: FfiPushDevicesSnapshot? = nil
    @State private var optimisticPushPrefs: PushPreferences? = nil
    @State private var pushMutationGeneration: UInt64 = 0
    @State private var activePushMutationTask: Task<Void, Never>? = nil
    @State private var isLoadingPush: Bool = false
    @State private var isSavingPushGateway: Bool = false
    @State private var pushError: String? = nil
    @State private var testingPushDeviceId: String? = nil
    @State private var pendingUnregisterDevice: FfiPushDeviceRecord? = nil

    @State private var isGatewayDisclosureExpanded: Bool = false
    @State private var pushGatewayUrlDraft: String = ""
    @State private var pushGatewayTokenDraft: String = ""
    @State private var clearExistingGatewayToken: Bool = false

    private var effectiveHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: effectiveHostId, store: store)
    }

    private var isHostOnline: Bool {
        OrbitSettingsHostScope.isHostOnline(effectiveHostId, store: store)
    }

    var body: some View {
        let _ = l10n.revision

        Group {
            notificationsAndQuietHoursSection
            mobilePushDevicesSection
        }
        .task(id: isSettingsVisible) {
            guard isSettingsVisible else { return }
            await refreshNotificationAuthorizationStatus()
        }
        .task(id: "\(isSettingsVisible)::\(effectiveHostId ?? "")::\(isHostOnline)") {
            guard isSettingsVisible else { return }
            activePushMutationTask?.cancel()
            activePushMutationTask = nil
            pushMutationGeneration &+= 1
            optimisticPushPrefs = nil
            await loadPushDevices()
        }
        .onDisappear {
            activePushMutationTask?.cancel()
            activePushMutationTask = nil
        }
        .confirmationDialog(
            OrbitL10n.tr("Unregister Push Device?"),
            isPresented: Binding(
                get: { pendingUnregisterDevice != nil },
                set: { if !$0 { pendingUnregisterDevice = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let device = pendingUnregisterDevice {
                Button(OrbitL10n.tr("Unregister Device"), role: .destructive) {
                    let targetId = device.deviceId
                    pendingUnregisterDevice = nil
                    Task { @MainActor in await unregisterPushDevice(deviceId: targetId) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingUnregisterDevice = nil
            }
        } message: {
            if let device = pendingUnregisterDevice {
                Text(
                    OrbitL10n.fmt(
                        "\"%@\" will stop receiving mobile push alerts from this host until paired again.",
                        device.deviceName.isEmpty ? device.deviceId : device.deviceName
                    )
                )
            }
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
                            ProgressView().controlSize(.mini)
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
            .orbitSettingsScrollAnchor("settings.notificationSoundTitle", highlightedId: highlightedSettingId)

            HStack(spacing: 8) {
                Text(OrbitL10n.tr("Preview Chimes"))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(OrbitL10n.tr("Default")) {
                    orbitSettingsChimePreviewPlayer.playTestChime(.default)
                }
                .controlSize(.small)
                Button(OrbitL10n.tr("Approval")) {
                    orbitSettingsChimePreviewPlayer.playTestChime(.approval)
                }
                .controlSize(.small)
                Button(OrbitL10n.tr("Error")) {
                    orbitSettingsChimePreviewPlayer.playTestChime(.error)
                }
                .controlSize(.small)
            }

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

    // MARK: Mobile Push Devices, Triggers, Quiet Hours & Push Gateway

    private var mobilePushDevicesSection: some View {
        Section {
            if let pushError {
                OrbitSettingsFeedbackBanner(message: pushError, tone: .danger) {
                    self.pushError = nil
                }
            }

            if !isHostOnline {
                Text(OrbitL10n.tr("Connect a host to manage registered iOS, Android, and HarmonyOS push devices."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            } else if isLoadingPush && pushSnapshot == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Loading push devices…"))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
            } else if let snapshot = pushSnapshot {
                let prefs = optimisticPushPrefs ?? Self.toMutablePushPreferences(snapshot.preferences)

                Toggle(
                    OrbitL10n.tr("Enable Mobile Push Delivery"),
                    isOn: Binding(
                        get: { prefs.enabled },
                        set: { enabled in
                            enqueuePushPreferenceMutation { $0.enabled = enabled }
                        }
                    )
                )

                Group {
                    Toggle(
                        OrbitL10n.tr("Push on Approval Required"),
                        isOn: Binding(
                            get: { prefs.notifyPermissionRequired },
                            set: { next in
                                enqueuePushPreferenceMutation { $0.notifyPermissionRequired = next }
                            }
                        )
                    )

                    Toggle(
                        OrbitL10n.tr("Push on Turn Completed"),
                        isOn: Binding(
                            get: { prefs.notifyTurnCompleted },
                            set: { next in
                                enqueuePushPreferenceMutation { $0.notifyTurnCompleted = next }
                            }
                        )
                    )

                    Toggle(
                        OrbitL10n.tr("Push on Agent Error"),
                        isOn: Binding(
                            get: { prefs.notifyAgentError },
                            set: { next in
                                enqueuePushPreferenceMutation { $0.notifyAgentError = next }
                            }
                        )
                    )

                    Toggle(
                        OrbitL10n.tr("Push on Goal Finished"),
                        isOn: Binding(
                            get: { prefs.notifyGoalFinished },
                            set: { next in
                                enqueuePushPreferenceMutation { $0.notifyGoalFinished = next }
                            }
                        )
                    )

                    Toggle(
                        OrbitL10n.tr("Push on Timer / Schedule Fired"),
                        isOn: Binding(
                            get: { prefs.notifyTimerFired },
                            set: { next in
                                enqueuePushPreferenceMutation { $0.notifyTimerFired = next }
                            }
                        )
                    )

                    Toggle(
                        OrbitL10n.tr("Include Message Previews in Push"),
                        isOn: Binding(
                            get: { prefs.includeMessagePreview },
                            set: { include in
                                enqueuePushPreferenceMutation { $0.includeMessagePreview = include }
                            }
                        )
                    )

                    Toggle(
                        OrbitL10n.tr("Mobile Push Quiet Hours"),
                        isOn: Binding(
                            get: { prefs.quietHoursEnabled },
                            set: { next in
                                enqueuePushPreferenceMutation { $0.quietHoursEnabled = next }
                            }
                        )
                    )

                    if prefs.quietHoursEnabled {
                        HStack(spacing: 14) {
                            Picker(
                                OrbitL10n.tr("Quiet Start"),
                                selection: Binding(
                                    get: { Int(prefs.quietStartHour) },
                                    set: { hour in
                                        enqueuePushPreferenceMutation {
                                            $0.quietStartHour = UInt8(clamping: hour)
                                        }
                                    }
                                )
                            ) {
                                ForEach(0..<24, id: \.self) { h in
                                    Text(String(format: "%02d:00", h)).tag(h)
                                }
                            }

                            Picker(
                                OrbitL10n.tr("Quiet End"),
                                selection: Binding(
                                    get: { Int(prefs.quietEndHour) },
                                    set: { hour in
                                        enqueuePushPreferenceMutation {
                                            $0.quietEndHour = UInt8(clamping: hour)
                                        }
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
                .disabled(!prefs.enabled)

                DisclosureGroup(
                    OrbitL10n.tr("Custom Push Gateway & Auth Token"),
                    isExpanded: $isGatewayDisclosureExpanded
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("https://push.orbit.dev (blank = default gateway)", text: $pushGatewayUrlDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))

                        HStack(spacing: 8) {
                            SecureField(
                                prefs.hasGatewayAuthToken && !clearExistingGatewayToken
                                    ? OrbitL10n.tr("Gateway token saved — enter new token to rotate")
                                    : OrbitL10n.tr("Optional Gateway Auth Token"),
                                text: $pushGatewayTokenDraft
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .onChange(of: pushGatewayTokenDraft) { _, next in
                                if !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    clearExistingGatewayToken = false
                                }
                            }

                            if prefs.hasGatewayAuthToken,
                               pushGatewayTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                if clearExistingGatewayToken {
                                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Will Clear"), tone: .warning)
                                    Button(OrbitL10n.tr("Keep")) {
                                        clearExistingGatewayToken = false
                                    }
                                    .controlSize(.small)
                                } else {
                                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Saved"), tone: .success)
                                    Button(OrbitL10n.tr("Clear Token")) {
                                        clearExistingGatewayToken = true
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }

                        HStack {
                            Spacer()
                            Button {
                                Task { @MainActor in await savePushGatewaySettings(current: prefs) }
                            } label: {
                                if isSavingPushGateway {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Text(OrbitL10n.tr("Save Gateway"))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isSavingPushGateway)
                        }
                    }
                    .padding(.top, 6)
                }

                if snapshot.devices.isEmpty {
                    Text(OrbitL10n.tr("No mobile devices registered on this host yet. Open Orbit on iOS, Android, or HarmonyOS and pair with this host."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                } else {
                    ForEach(snapshot.devices, id: \.deviceId) { device in
                        HStack(spacing: 10) {
                            Image(systemName: pushPlatformIcon(device.platform))
                                .foregroundStyle(palette.fgSecondary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(device.deviceName.isEmpty ? device.deviceId : device.deviceName)
                                        .fontWeight(.medium)
                                    OrbitSettingsStatusBadge(
                                        text: pushPlatformLabel(device.platform),
                                        tone: .info
                                    )
                                    if device.sandbox {
                                        OrbitSettingsStatusBadge(text: "Sandbox", tone: .warning)
                                    }
                                }
                                Text(device.maskedToken)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                if let err = device.lastError, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(palette.danger)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Button {
                                Task { @MainActor in await sendTestPush(deviceId: device.deviceId) }
                            } label: {
                                if testingPushDeviceId == device.deviceId {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Text(OrbitL10n.tr("Test"))
                                }
                            }
                            .controlSize(.small)
                            .disabled(testingPushDeviceId != nil)

                            Button(role: .destructive) {
                                pendingUnregisterDevice = device
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                            .help(OrbitL10n.tr("Unregister device"))
                        }
                    }
                }
            } else {
                Text(OrbitL10n.tr("No push devices registered yet."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            }
        } header: {
            HStack {
                Text(OrbitL10n.tr("Mobile Push Devices"))
                Spacer()
                OrbitSettingsInlineHostPickerMenu(store: store, selectedHostId: effectiveHostId)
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

    private func loadPushDevices() async {
        guard isHostOnline,
              let capturedHostId = effectiveHostId,
              let core = store.session?.core else {
            pushSnapshot = nil
            return
        }
        isLoadingPush = true
        pushError = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isLoadingPush = false
            }
        }
        do {
            let fetched = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPushDevices(hostId: capturedHostId)
            }
            guard !Task.isCancelled, isCurrentHost(capturedHostId) else { return }
            applyPushSnapshot(fetched)
        } catch {
            guard !Task.isCancelled, isCurrentHost(capturedHostId) else { return }
            pushError = error.localizedDescription
        }
    }

    private static func toMutablePushPreferences(_ prefs: FfiPushPreferences) -> PushPreferences {
        PushPreferences(
            enabled: prefs.enabled,
            notifyPermissionRequired: prefs.notifyPermissionRequired,
            notifyTurnCompleted: prefs.notifyTurnCompleted,
            notifyAgentError: prefs.notifyAgentError,
            notifyGoalFinished: prefs.notifyGoalFinished,
            notifyTimerFired: prefs.notifyTimerFired,
            includeMessagePreview: prefs.includeMessagePreview,
            quietHoursEnabled: prefs.quietHoursEnabled,
            quietStartHour: prefs.quietStartHour,
            quietEndHour: prefs.quietEndHour,
            pushGatewayUrl: prefs.pushGatewayUrl,
            hasGatewayAuthToken: prefs.hasGatewayAuthToken
        )
    }

    private func applyPushSnapshot(_ fetched: FfiPushDevicesSnapshot) {
        pushSnapshot = fetched
        optimisticPushPrefs = Self.toMutablePushPreferences(fetched.preferences)
        pushGatewayUrlDraft = fetched.preferences.pushGatewayUrl ?? ""
        pushGatewayTokenDraft = ""
        clearExistingGatewayToken = false
    }

    private func enqueuePushPreferenceMutation(mutate: (inout PushPreferences) -> Void) {
        guard let capturedHostId = effectiveHostId,
              let core = store.session?.core,
              let base = optimisticPushPrefs ?? pushSnapshot.map({ Self.toMutablePushPreferences($0.preferences) }) else {
            return
        }
        var next = base
        mutate(&next)
        optimisticPushPrefs = next
        pushError = nil

        pushMutationGeneration &+= 1
        let generation = pushMutationGeneration
        let targetPrefs = next
        let previousTask = activePushMutationTask

        activePushMutationTask = Task { @MainActor in
            _ = await previousTask?.value
            guard !Task.isCancelled, isCurrentHost(capturedHostId) else { return }
            guard pushMutationGeneration == generation else { return }
            let req = UpdatePushPreferencesRequest(
                preferences: targetPrefs,
                gatewayAuthToken: nil,
                keepExistingGatewayToken: true
            )
            do {
                let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.updatePushPreferences(hostId: capturedHostId, req: req)
                }
                guard isCurrentHost(capturedHostId) else { return }
                if pushMutationGeneration == generation {
                    applyPushSnapshot(updated)
                }
            } catch is CancellationError {
                return
            } catch {
                guard isCurrentHost(capturedHostId) else { return }
                if pushMutationGeneration == generation {
                    if let snap = pushSnapshot {
                        optimisticPushPrefs = Self.toMutablePushPreferences(snap.preferences)
                    }
                    pushError = error.localizedDescription
                    store.showToast(error.localizedDescription, style: .error)
                }
            }
        }
    }

    private func savePushGatewaySettings(current: PushPreferences) async {
        guard let capturedHostId = effectiveHostId, let core = store.session?.core else { return }
        isSavingPushGateway = true
        pushError = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSavingPushGateway = false
            }
        }

        let cleanUrl = pushGatewayUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = pushGatewayTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let keepToken = cleanToken.isEmpty && !clearExistingGatewayToken
        let nextHasToken = !cleanToken.isEmpty || (keepToken && current.hasGatewayAuthToken)

        let next = PushPreferences(
            enabled: current.enabled,
            notifyPermissionRequired: current.notifyPermissionRequired,
            notifyTurnCompleted: current.notifyTurnCompleted,
            notifyAgentError: current.notifyAgentError,
            notifyGoalFinished: current.notifyGoalFinished,
            notifyTimerFired: current.notifyTimerFired,
            includeMessagePreview: current.includeMessagePreview,
            quietHoursEnabled: current.quietHoursEnabled,
            quietStartHour: current.quietStartHour,
            quietEndHour: current.quietEndHour,
            pushGatewayUrl: cleanUrl.isEmpty ? nil : cleanUrl,
            hasGatewayAuthToken: nextHasToken
        )
        let req = UpdatePushPreferencesRequest(
            preferences: next,
            gatewayAuthToken: cleanToken.isEmpty ? nil : cleanToken,
            keepExistingGatewayToken: keepToken
        )
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updatePushPreferences(hostId: capturedHostId, req: req)
            }
            guard isCurrentHost(capturedHostId) else { return }
            applyPushSnapshot(updated)
            store.showToast(OrbitL10n.tr("Saved push gateway settings"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            pushError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func sendTestPush(deviceId: String) async {
        guard let capturedHostId = effectiveHostId, let core = store.session?.core else { return }
        testingPushDeviceId = deviceId
        defer {
            if isCurrentHost(capturedHostId) {
                testingPushDeviceId = nil
            }
        }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.testPushNotification(hostId: capturedHostId, deviceId: deviceId)
            }
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(
                "\(OrbitL10n.tr("Push test")): \(result.delivered)/\(result.attempted) · \(result.detail)",
                style: result.delivered > 0 ? .success : .warning
            )
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            pushError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func unregisterPushDevice(deviceId: String) async {
        guard let capturedHostId = effectiveHostId, let core = store.session?.core else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.unregisterPushDevice(hostId: capturedHostId, deviceId: deviceId)
            }
            guard isCurrentHost(capturedHostId) else { return }
            applyPushSnapshot(updated)
            store.showToast(OrbitL10n.tr("Unregistered push device"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            pushError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func pushPlatformIcon(_ platform: FfiPushPlatform) -> String {
        switch platform {
        case .apns: return "iphone"
        case .fcm: return "apps.iphone"
        case .harmonyPushKit: return "iphone.gen3"
        }
    }

    private func pushPlatformLabel(_ platform: FfiPushPlatform) -> String {
        switch platform {
        case .apns: return "APNs"
        case .fcm: return "FCM"
        case .harmonyPushKit: return "Harmony"
        }
    }
}
