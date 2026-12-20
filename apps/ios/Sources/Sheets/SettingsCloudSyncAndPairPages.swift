import SwiftUI
import UIKit

struct OrbitSettingsPairHostPage: View {
    @ObservedObject var store: OrbitIosStore
    let focusKey: String?
    let onPaired: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var pairUriInput: String = ""
    @State private var isScannerSheetPresented: Bool = false
    @State private var isPairing: Bool = false
    @State private var errorMessage: String? = nil
    @State private var isMounted: Bool = true
    @State private var syncPairTask: Task<Void, Never>? = nil

    private var trimmedUri: String {
        pairUriInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let isActionDisabled = trimmedUri.isEmpty || isPairing

        List {
            Section {
                Button {
                    OrbitHaptics.trigger(.action)
                    isScannerSheetPresented = true
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(OrbitTypography.icon)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Scan QR Code"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget + 4)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .orbitSettingsFocusHighlight("pair_host", activeFocusKey: focusKey)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .orbitSubpageClearRow()
            }

            Section {
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    HStack(spacing: OrbitSpacing.sm) {
                        TextField("orbit://pair?...", text: $pairUriInput)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit { submitManualPair() }
                            .frame(minHeight: OrbitSpacing.hitTarget)

                        Button {
                            if let pasted = UIPasteboard.general.string {
                                pairUriInput = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                OrbitHaptics.trigger(.selection)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Paste"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(palette.subtleFill, in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    }

                    if let err = errorMessage, !err.isEmpty {
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.danger)
                    }
                }
                .orbitSubpageRowSurface(
                    palette,
                    insets: EdgeInsets(top: OrbitSpacing.sm, leading: OrbitSpacing.lg, bottom: OrbitSpacing.sm, trailing: OrbitSpacing.lg)
                )
            } header: {
                OrbitSubpageSectionHeader(title: OrbitL10n.tr("Pairing URI"))
            }

            Section {
                Button {
                    submitManualPair()
                } label: {
                    HStack(spacing: 6) {
                        if isPairing {
                            OrbitSpinnerRingView(color: palette.fgPrimary, size: 13)
                                .accessibilityHidden(true)
                        }
                        Text(isPairing ? OrbitL10n.tr("Pairing…") : OrbitL10n.tr("Pair Host"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .opacity(isActionDisabled ? 0.45 : 1.0)
                    .contentShape(Rectangle())
                }
                .tint(palette.fgPrimary)
                .disabled(isActionDisabled)
                .orbitSubpageRowSurface(
                    palette,
                    insets: EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
                )
            }
        }
        .orbitSubpageListStyle(palette)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(OrbitL10n.tr("Pair New Host"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { isMounted = true }
        .onDisappear {
            isMounted = false
            syncPairTask?.cancel()
            syncPairTask = nil
        }
        .sheet(isPresented: $isScannerSheetPresented) {
            QrPairSheet(store: store, onPaired: onPaired)
                .environment(\.orbitPalette, palette)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

    private func submitManualPair() {
        let uri = trimmedUri
        guard !uri.isEmpty, !isPairing else { return }
        isPairing = true
        errorMessage = nil
        OrbitHaptics.trigger(.action)
        if uri.lowercased().hasPrefix("orbit://sync") {
            syncPairTask?.cancel()
            syncPairTask = Task { @MainActor in
                let result = await store.importCloudSyncDeviceLinkAsync(uri: uri)
                guard !Task.isCancelled, isMounted else { return }
                isPairing = false
                syncPairTask = nil
                if result.ok {
                    pairUriInput = ""
                    onPaired()
                } else {
                    errorMessage = result.error ?? store.lastError ?? OrbitL10n.tr("Invalid pairing or sync URI.")
                }
            }
            return
        }
        store.pairHostAsync(uri: uri) { ok in
            isPairing = false
            guard isMounted else { return }
            if ok {
                pairUriInput = ""
                onPaired()
            } else {
                errorMessage = store.lastError ?? OrbitL10n.tr("Failed to pair host.")
            }
        }
    }
}

struct OrbitSettingsCloudSyncPage: View {
    @ObservedObject var store: OrbitIosStore
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var cloudServerUrlInput = ""
    @State private var cloudPassphraseInput = ""
    @State private var cloudConfirmPassphraseInput = ""
    @State private var cloudGeneratedKey: String? = nil
    @State private var isScanLinkPresented = false
    @State private var confirmSignOut = false

    private static let cardInsets = EdgeInsets(top: OrbitSpacing.lg, leading: OrbitSpacing.lg, bottom: OrbitSpacing.lg, trailing: OrbitSpacing.lg)

    private func formatAccountHandle(_ status: FfiCloudSyncStatus) -> String {
        if let login = status.accountLogin?.trimmingCharacters(in: .whitespacesAndNewlines), !login.isEmpty {
            if status.authProvider == "github", !login.contains("@") {
                return "@\(login)"
            }
            return login
        }
        return status.accountName ?? "Orbit Cloud"
    }

    var body: some View {
        let status = store.cloudSyncStatus
        let state = status?.state ?? .signedOut
        let serverConfigured = status?.serverConfigured ?? false
        let combinedError = store.cloudSyncError ?? status?.lastError
        let isAuthError = state == .error || (combinedError.map {
            let low = $0.lowercased()
            return low.contains("401") || low.contains("bad credentials") || low.contains("expired") || low.contains("revoked")
        } ?? false)
        let badge = statusBadgeInfo(state: state, isAuthError: isAuthError)
        let reauthProvider: FfiCloudAuthProvider = (status?.authProvider == "google") ? .google : .github

        List {
            Section {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let flow = store.cloudSyncAuthFlow {
                        authFlowContent(flow)
                    } else if state == .signedOut {
                        signedOutContent(serverConfigured: serverConfigured)
                    } else if state == .locked, let status {
                        lockedContent(status)
                    } else if let status {
                        readyContent(status)
                    }

                    if let err = combinedError, !err.isEmpty {
                        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.danger)

                            if (isAuthError || state == .error) && store.cloudSyncAuthFlow == nil {
                                Button {
                                    store.startCloudLogin(
                                        provider: reauthProvider,
                                        serverUrlOverride: cloudServerUrlInput.isEmpty ? nil : cloudServerUrlInput
                                    )
                                } label: {
                                    HStack(spacing: 6) {
                                        if store.cloudSyncBusy {
                                            OrbitSpinnerRingView(color: palette.onPrimary, size: 13)
                                                .accessibilityHidden(true)
                                        } else {
                                            Image(systemName: "arrow.clockwise")
                                                .font(OrbitTypography.iconSmall)
                                                .accessibilityHidden(true)
                                        }
                                        Text(OrbitL10n.tr("Sign In Again"))
                                            .font(OrbitTypography.meta(.semibold))
                                    }
                                    .foregroundStyle(palette.onPrimary)
                                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(store.cloudSyncBusy)
                            }
                        }
                    }
                }
                .orbitSubpageRowSurface(palette, focusKey: "cloud_sync", activeFocusKey: focusKey, insets: Self.cardInsets)
            } header: {
                OrbitSubpageSectionHeader(
                    title: OrbitL10n.tr("Orbit Cloud Vault"),
                    trailingBadgeText: badge?.text,
                    trailingBadgeColor: badge?.color
                )
            }
        }
        .orbitSubpageListStyle(palette)
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                store.refreshCloudSyncStatus()
                store.reloadFleet()
            }
        }
        .navigationTitle(OrbitL10n.tr("Cloud Sync"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            store.refreshCloudSyncStatus()
            if cloudServerUrlInput.isEmpty, let overrideUrl = store.cloudSyncStatus?.serverUrlOverride {
                cloudServerUrlInput = overrideUrl
            }
        }
        .onChange(of: store.cloudSyncStatus?.state) { _, nextState in
            if nextState == .ready {
                cloudPassphraseInput = ""
                cloudConfirmPassphraseInput = ""
                cloudGeneratedKey = nil
            }
        }
        .sheet(isPresented: $isScanLinkPresented) {
            QrPairSheet(store: store)
                .environment(\.orbitPalette, palette)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            OrbitL10n.tr("Sign out of Cloud Sync?"),
            isPresented: $confirmSignOut,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Sign Out"), role: .destructive) {
                OrbitHaptics.trigger(.warning)
                store.logoutCloudSync(clearLocalHosts: false)
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Paired hosts on this device will remain intact."))
        }
    }

    private func statusBadgeInfo(state: FfiCloudSyncState, isAuthError: Bool) -> (text: String, color: Color)? {
        if state == .error || isAuthError {
            return (OrbitL10n.tr("Auth Expired"), palette.danger)
        }
        if state == .ready {
            return (OrbitL10n.tr("Synced"), palette.direct)
        }
        if state == .locked {
            return (OrbitL10n.tr("Locked"), palette.warning)
        }
        return nil
    }

    private func authFlowContent(_ flow: FfiCloudAuthFlowStart) -> some View {
        let providerLabel = flow.provider == .google ? "Google" : "GitHub"
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitSpinnerRingView(color: palette.fgPrimary, size: 14)
                    .accessibilityHidden(true)
                Text(OrbitL10n.fmt("Waiting for %@ sign-in…", providerLabel))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
            }

            Text(OrbitL10n.tr("Finish signing in in your browser. Orbit will connect automatically once approved."))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)

            HStack(spacing: OrbitSpacing.sm) {
                Button {
                    if let url = URL(string: flow.authorizeUrl) {
                        OrbitExternalLinkRouter.open(url, mode: .externalBrowser)
                    }
                } label: {
                    Text(OrbitL10n.tr("Reopen Browser"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)

                Button {
                    store.cancelCloudLogin()
                } label: {
                    Text(OrbitL10n.tr("Cancel"))
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.sm)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func signedOutContent(serverConfigured: Bool) -> some View {
        Text(OrbitL10n.tr("Sync paired hosts, projects, and preferences across all your devices with end-to-end encryption. Sign in once with GitHub or Google — no manual tokens or device limits."))
            .font(OrbitTypography.meta(.regular))
            .foregroundStyle(palette.fgSecondary)

        if !serverConfigured {
            TextField(OrbitL10n.tr("Orbit Cloud Sync URL (https://…workers.dev)"), text: $cloudServerUrlInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, OrbitSpacing.md)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }

        let canStartLogin = serverConfigured || !cloudServerUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        Button {
            store.startCloudLogin(
                provider: .github,
                serverUrlOverride: cloudServerUrlInput.isEmpty ? nil : cloudServerUrlInput
            )
        } label: {
            HStack(spacing: 6) {
                if store.cloudSyncBusy {
                    OrbitSpinnerRingView(color: palette.onPrimary, size: 13)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(OrbitTypography.iconSmall)
                        .accessibilityHidden(true)
                }
                Text(OrbitL10n.tr("Continue with GitHub"))
                    .font(OrbitTypography.subhead(.semibold))
            }
            .foregroundStyle(palette.onPrimary)
            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
            .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(store.cloudSyncBusy || !canStartLogin)

        Button {
            store.startCloudLogin(
                provider: .google,
                serverUrlOverride: cloudServerUrlInput.isEmpty ? nil : cloudServerUrlInput
            )
        } label: {
            HStack(spacing: 6) {
                if store.cloudSyncBusy {
                    OrbitSpinnerRingView(color: palette.fgPrimary, size: 13)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "globe")
                        .font(OrbitTypography.iconSmall)
                        .accessibilityHidden(true)
                }
                Text(OrbitL10n.tr("Continue with Google"))
                    .font(OrbitTypography.subhead(.semibold))
            }
            .foregroundStyle(palette.fgPrimary)
            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(store.cloudSyncBusy || !canStartLogin)

        OrbitHairline()

        Button {
            OrbitHaptics.trigger(.selection)
            isScanLinkPresented = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "qrcode.viewfinder")
                    .font(OrbitTypography.iconSmall)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Scan 1-Step Device Link QR"))
                    .font(OrbitTypography.subhead(.semibold))
            }
            .foregroundStyle(palette.fgPrimary)
            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private func lockedContent(_ status: FfiCloudSyncStatus) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(formatAccountHandle(status))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(status.remoteVaultExists
                    ? OrbitL10n.tr("Encrypted vault found — enter Sync Passphrase to unlock.")
                    : OrbitL10n.tr("Create a Sync Passphrase to encrypt your first vault."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
            }
            Spacer()
            Button {
                OrbitHaptics.trigger(.warning)
                confirmSignOut = true
            } label: {
                Text(OrbitL10n.tr("Sign Out"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.danger)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }

        if let gen = cloudGeneratedKey {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack {
                    Text(OrbitL10n.tr("Generated Recovery Key (save it!)"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.direct)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = gen
                        OrbitHaptics.trigger(.selection)
                        store.showToast(OrbitL10n.tr("Recovery Key copied"))
                    } label: {
                        Text(OrbitL10n.tr("Copy"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.accentSky)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(OrbitL10n.tr("Copy recovery key"))
                }
                Text(gen)
                    .font(OrbitTypography.code(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
            }
            .padding(OrbitSpacing.md)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }

        SecureField(
            status.remoteVaultExists
                ? OrbitL10n.tr("Sync Passphrase or Recovery Key")
                : OrbitL10n.tr("Create Sync Passphrase"),
            text: $cloudPassphraseInput
        )
        .font(OrbitTypography.subhead(.regular))
        .foregroundStyle(palette.fgPrimary)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .padding(.horizontal, OrbitSpacing.md)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

        if !status.remoteVaultExists && cloudGeneratedKey == nil {
            SecureField(OrbitL10n.tr("Confirm Sync Passphrase"), text: $cloudConfirmPassphraseInput)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, OrbitSpacing.md)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }

        HStack(spacing: OrbitSpacing.sm) {
            Button {
                if !status.remoteVaultExists && cloudGeneratedKey == nil && cloudPassphraseInput != cloudConfirmPassphraseInput {
                    store.cloudSyncError = OrbitL10n.tr("Sync Passphrases do not match.")
                    return
                }
                store.unlockCloudSyncWithPassphrase(cloudPassphraseInput)
            } label: {
                Text(store.cloudSyncBusy
                    ? OrbitL10n.tr("Unlocking…")
                    : (status.remoteVaultExists ? OrbitL10n.tr("Unlock & Sync") : OrbitL10n.tr("Encrypt & Sync")))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(store.cloudSyncBusy)

            if !status.remoteVaultExists {
                Button {
                    let rec = store.generateCloudSyncPassphrase()
                    cloudGeneratedKey = rec
                    cloudPassphraseInput = rec
                    cloudConfirmPassphraseInput = rec
                } label: {
                    Text(OrbitL10n.tr("Generate Key"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func readyContent(_ status: FfiCloudSyncStatus) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(formatAccountHandle(status))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.fmt(
                    "%d hosts · %d projects · rev #%llu",
                    Int(status.syncedHostCount),
                    Int(status.syncedProjectCount),
                    status.lastVaultRevision
                ))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .monospacedDigit()
            }
            Spacer()
            Button {
                OrbitHaptics.trigger(.action)
                store.syncCloudNow()
            } label: {
                HStack(spacing: OrbitSpacing.xs) {
                    if store.cloudSyncBusy {
                        OrbitSpinnerRingView(color: palette.onPrimary, size: 12)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(OrbitTypography.iconMicro)
                            .accessibilityHidden(true)
                    }
                    Text(OrbitL10n.tr("Sync"))
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.onPrimary)
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(palette.primary, in: Capsule())
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(store.cloudSyncBusy)
        }

        OrbitHairline()

        Toggle(isOn: Binding(
            get: { status.autoSyncEnabled },
            set: { store.setCloudAutoSync($0) }
        )) {
            Text(OrbitL10n.tr("Auto-sync changes"))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
        }
        .tint(palette.direct)

        Toggle(isOn: Binding(
            get: { !status.instantUnlockEnabled },
            set: { store.setCloudSyncManualPassphraseMode($0) }
        )) {
            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.tr("Require manual passphrase"))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Off = new devices auto-unlock automatically without entering a passphrase."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .tint(palette.direct)

        OrbitHairline()

        HStack(spacing: OrbitSpacing.xs) {
            Button {
                Task { @MainActor in
                    if let uri = await store.exportCloudSyncDeviceLinkUri() {
                        UIPasteboard.general.string = uri
                        OrbitHaptics.trigger(.selection)
                        store.showToast(OrbitL10n.tr("Device Link URI copied — keep secret"))
                    } else {
                        store.showToast(OrbitL10n.tr("Unlock Cloud Sync first"), isWarning: true)
                    }
                }
            } label: {
                Text(OrbitL10n.tr("Copy Link URI"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.accentSky)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)

            Spacer(minLength: OrbitSpacing.xs)
            Button {
                OrbitHaptics.trigger(.warning)
                confirmSignOut = true
            } label: {
                Text(OrbitL10n.tr("Sign Out"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.danger)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
    }
}
