import SwiftUI

// MARK: - Group 1: Notifications Subpage

struct OrbitSettingsNotificationsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?
    let cachedSnapshot: OrbitScopedPushSnapshot?
    let onSnapshotUpdated: ((String, FfiPushDevicesSnapshot) -> Void)?

    @Environment(\.orbitPalette) private var palette
    @State private var snapshot: FfiPushDevicesSnapshot? = nil
    @State private var snapshotHostId: String = ""
    @State private var loadedScopeKey: String = ""
    @State private var loading: Bool = false
    @State private var saving: Bool = false
    @State private var errorText: String? = nil
    @State private var scopeNonce: UInt64 = 0
    @State private var loadNonce: UInt64 = 0
    @State private var retryTask: Task<Void, Never>? = nil
    @State private var saveTask: Task<Void, Never>? = nil

    init(
        store: OrbitIosStore,
        hostId: String,
        rootEpoch: UInt64,
        focusKey: String?,
        cachedSnapshot: OrbitScopedPushSnapshot? = nil,
        onSnapshotUpdated: ((String, FfiPushDevicesSnapshot) -> Void)? = nil
    ) {
        self.store = store
        self.hostId = hostId
        self.rootEpoch = rootEpoch
        self.focusKey = focusKey
        self.cachedSnapshot = cachedSnapshot
        self.onSnapshotUpdated = onSnapshotUpdated
    }

    private var normalizedHostId: String {
        hostId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var scopeKey: String {
        "\(normalizedHostId)::\(rootEpoch)"
    }

    /// Strictly bound to `normalizedHostId` — never falls back to un-keyed `store.pushDevicesSnapshot`
    /// or synthetic defaults so another host's preferences can never leak into or overwrite `hostId`.
    private var activePrefs: FfiPushPreferences? {
        let target = normalizedHostId
        guard !target.isEmpty else { return nil }
        if let snapshot, snapshotHostId == target {
            return snapshot.preferences
        }
        if let cachedSnapshot, cachedSnapshot.hostId == target {
            return cachedSnapshot.snapshot.preferences
        }
        return nil
    }

    private var isAwaitingLoad: Bool {
        loading || loadedScopeKey != scopeKey
    }

    private var canMutatePrefs: Bool {
        let target = normalizedHostId
        return !target.isEmpty
            && !loading
            && !saving
            && loadedScopeKey == scopeKey
            && snapshot != nil
            && snapshotHostId == target
    }

    private var scopedHostCompactName: String? {
        guard store.hosts.count > 1 else { return nil }
        let target = normalizedHostId
        guard !target.isEmpty,
              let host = store.hosts.first(where: { $0.hostId == target }) else {
            return nil
        }
        return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
    }

    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
    }

    var body: some View {
        let target = normalizedHostId
        let livePrefs = activePrefs
        let masterLocked = !canMutatePrefs

        List {
            // 1. Live Activity (iOS Dynamic Island & Lock Screen)
            Section {
                Toggle(isOn: Binding(
                    get: { store.liveActivitiesEnabled },
                    set: { enabled in
                        OrbitHaptics.trigger(.selection)
                        store.setLiveActivitiesEnabled(enabled)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Live Activity"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Dynamic Island & Lock Screen agent status + approval badge"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .tint(palette.direct)
                .padding(.vertical, 10)
                .frame(minHeight: 54)
                .listRowInsets(rowInsets)
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "notifications", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                Text(OrbitL10n.tr("Live Activity"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
            }

            // 2. Notification Preferences (Pruned H-53: ONLY meaningful toggles, ZERO token/test card!)
            Section {
                if let err = errorText, !err.isEmpty {
                    HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 10)
                    .accessibilityElement(children: .combine)
                    .listRowInsets(rowInsets)
                    .listRowBackground(palette.elevated)
                    .listRowSeparatorTint(palette.hairline)
                }

                if target.isEmpty {
                    alertsEmptyStateRow(
                        icon: "bell.slash",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to manage alert preferences."),
                        showRetry: false
                    )
                } else if isAwaitingLoad && livePrefs == nil {
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Loading…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 12)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .accessibilityElement(children: .combine)
                    .listRowInsets(rowInsets)
                    .listRowBackground(palette.elevated)
                    .listRowSeparatorTint(palette.hairline)
                } else if let prefs = livePrefs {
                    let subToggleDisabled = masterLocked || !prefs.enabled

                    notificationToggleRow(
                        title: OrbitL10n.tr("Allow Notifications"),
                        subtitle: OrbitL10n.tr("Receive alerts when agents need input or finish work"),
                        isBold: true,
                        value: prefs.enabled,
                        disabled: masterLocked,
                        dimWhenDisabled: isAwaitingLoad || snapshotHostId != target
                    ) { nextVal in
                        guard canMutatePrefs else { return }
                        if nextVal {
                            store.requestPushPermissionsAndRegister()
                        }
                        var next = prefs.asPushPreferences
                        next.enabled = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Approval Requests"),
                        isBold: false,
                        value: prefs.notifyPermissionRequired,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyPermissionRequired = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Task Completions"),
                        isBold: false,
                        value: prefs.notifyTurnCompleted,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyTurnCompleted = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Agent Errors"),
                        isBold: false,
                        value: prefs.notifyAgentError,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyAgentError = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Goal Finished"),
                        isBold: false,
                        value: prefs.notifyGoalFinished,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyGoalFinished = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Background Wakeups"),
                        isBold: false,
                        value: prefs.notifyTimerFired,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyTimerFired = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Include Message Preview"),
                        isBold: false,
                        value: prefs.includeMessagePreview,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.includeMessagePreview = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    if !isAwaitingLoad && snapshotHostId != target {
                        Button {
                            triggerRetryLoad()
                        } label: {
                            HStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Retry"))
                                    .font(OrbitTypography.subhead(.semibold))
                            }
                            .foregroundStyle(palette.primary)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .center)
                            .contentShape(Rectangle())
                        }
                        .listRowInsets(rowInsets)
                        .listRowBackground(palette.elevated)
                        .listRowSeparatorTint(palette.hairline)
                    }
                } else {
                    alertsEmptyStateRow(
                        icon: "bell.slash",
                        title: OrbitL10n.tr("Unable to Load Alert Preferences"),
                        subtitle: OrbitL10n.tr("Check that this host is online and try again."),
                        showRetry: true
                    )
                }
            } header: {
                HStack(spacing: OrbitSpacing.xs + 2) {
                    Text(OrbitL10n.tr("Alerts"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                    if (loading && livePrefs != nil) || saving {
                        OrbitSpinnerRingView(color: palette.fgMuted, size: 10)
                            .accessibilityHidden(true)
                    }
                }
            } footer: {
                if let hostLabel = scopedHostCompactName {
                    Text(OrbitL10n.fmt("Applies to %@", hostLabel))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
        .orbitSoftScrollEdgeEffect()
        .refreshable {
            guard !saving else { return }
            retryTask?.cancel()
            retryTask = nil
            await OrbitSettingsRefreshHelper.settle {
                await loadPushPreferences()
            }
        }
        .navigationTitle(OrbitL10n.tr("Notifications"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scopeKey) {
            retryTask?.cancel()
            retryTask = nil
            saveTask?.cancel()
            saveTask = nil
            scopeNonce &+= 1
            loadNonce &+= 1
            saving = false
            snapshot = nil
            snapshotHostId = ""
            errorText = nil
            if normalizedHostId.isEmpty {
                loading = false
                loadedScopeKey = scopeKey
                return
            }
            await loadPushPreferences()
        }
        .onDisappear {
            scopeNonce &+= 1
            loadNonce &+= 1
            retryTask?.cancel()
            retryTask = nil
            saveTask?.cancel()
            saveTask = nil
            loading = false
            saving = false
        }
    }

    @ViewBuilder
    private func alertsEmptyStateRow(
        icon: String,
        title: String,
        subtitle: String,
        showRetry: Bool
    ) -> some View {
        VStack(spacing: OrbitSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 40, height: 40)
                .background(palette.subtleFill, in: Circle())
                .accessibilityHidden(true)

            Text(title)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .multilineTextAlignment(.center)

            Text(subtitle)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)

            if showRetry {
                Button {
                    triggerRetryLoad()
                } label: {
                    Text(OrbitL10n.tr("Retry"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: OrbitSpacing.hitTarget - 10)
                }
                .buttonStyle(.bordered)
                .tint(palette.primary)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .padding(.top, OrbitSpacing.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, OrbitSpacing.lg)
        .accessibilityElement(children: showRetry ? .contain : .combine)
        .listRowInsets(rowInsets)
        .listRowBackground(palette.elevated)
        .listRowSeparatorTint(palette.hairline)
    }

    private func notificationToggleRow(
        title: String,
        subtitle: String? = nil,
        isBold: Bool,
        value: Bool,
        disabled: Bool,
        dimWhenDisabled: Bool = true,
        onChange: @escaping (Bool) -> Void
    ) -> some View {
        Toggle(isOn: Binding(
            get: { value },
            set: { nextVal in
                guard !disabled, nextVal != value else { return }
                onChange(nextVal)
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(OrbitTypography.subhead(isBold ? .medium : .regular))
                    .foregroundStyle(palette.fgPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
            }
        }
        .tint(palette.direct)
        .disabled(disabled)
        .opacity(disabled && dimWhenDisabled ? 0.55 : 1.0)
        .padding(.vertical, 10)
        .frame(minHeight: subtitle == nil ? OrbitSpacing.hitTarget : 54)
        .listRowInsets(rowInsets)
        .listRowBackground(palette.elevated)
        .listRowSeparatorTint(palette.hairline)
    }

    @MainActor
    private func triggerRetryLoad() {
        guard !loading, !saving, !normalizedHostId.isEmpty else { return }
        OrbitHaptics.trigger(.selection)
        retryTask?.cancel()
        let capturedNonce = scopeNonce
        retryTask = Task { @MainActor in
            await loadPushPreferences()
            if scopeNonce == capturedNonce {
                retryTask = nil
            }
        }
    }

    @MainActor
    private func loadPushPreferences() async {
        let target = normalizedHostId
        let capturedScopeKey = scopeKey
        guard !target.isEmpty else {
            loading = false
            loadedScopeKey = capturedScopeKey
            return
        }
        let capturedNonce = scopeNonce
        loadNonce &+= 1
        let capturedLoadNonce = loadNonce
        loading = true
        errorText = nil
        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
            try core.listPushDevices(hostId: hid)
        }
        guard scopeNonce == capturedNonce, loadNonce == capturedLoadNonce else { return }
        loading = false
        loadedScopeKey = capturedScopeKey
        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success(snap):
            snapshot = snap
            snapshotHostId = target
            onSnapshotUpdated?(target, snap)
            if target == store.selectedHostId {
                store.pushDevicesSnapshot = snap
            }
        case .stale:
            break
        case let .failure(msg):
            errorText = msg
        }
    }

    @MainActor
    private func applyPushPreferences(_ prefs: PushPreferences, expectedHostId: String) {
        let target = normalizedHostId
        guard target == expectedHostId, canMutatePrefs else { return }
        let capturedNonce = scopeNonce
        let capturedScopeKey = scopeKey
        saveTask?.cancel()
        saving = true
        errorText = nil
        OrbitHaptics.trigger(.selection)
        let req = UpdatePushPreferencesRequest(
            preferences: prefs,
            gatewayAuthToken: nil,
            keepExistingGatewayToken: true
        )
        saveTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.updatePushPreferences(hostId: hid, req: req)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            saveTask = nil
            saving = false
            switch outcome {
            case let .success(snap):
                snapshot = snap
                snapshotHostId = target
                loadedScopeKey = capturedScopeKey
                onSnapshotUpdated?(target, snap)
                if target == store.selectedHostId {
                    store.pushDevicesSnapshot = snap
                }
            case .stale:
                break
            case let .failure(msg):
                errorText = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}
