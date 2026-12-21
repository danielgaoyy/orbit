import AppKit
import Foundation
import SwiftUI

// MARK: - 3. Cloud Sync Settings (Store-Persisted OAuth Flow, E2EE Vault, Device-Link QR & Manual Passphrase)

struct OrbitMacSettingsCloudSyncView: View {
    @Bindable var store: OrbitMacAppStore
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    // Server URL & Device-Link Import
    @State private var serverUrlInput: String = ""
    @State private var showServerUrlEditor: Bool = false
    @State private var deviceLinkInput: String = ""
    @State private var showDeviceLinkImport: Bool = false
    @State private var isImportingDeviceLink: Bool = false

    // Vault Unlock / Create
    @State private var passphraseInput: String = ""
    @State private var confirmPassphraseInput: String = ""
    @State private var generatedRecoveryKey: String? = nil
    @State private var isUnlockingVault: Bool = false

    // Ready state operations
    @State private var isSyncingNow: Bool = false
    @State private var lastSyncSummary: FfiCloudSyncResult? = nil
    @State private var exportedDeviceLinkUri: String? = nil
    @State private var isExportingDeviceLink: Bool = false
    @State private var showManualPassphraseSheet: Bool = false
    @State private var showSignOutSheet: Bool = false

    @State private var cloudError: String? = nil

    private var status: FfiCloudSyncStatus? {
        store.cloudSyncStatus
    }

    private var state: FfiCloudSyncState {
        status?.state ?? .signedOut
    }

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                if let displayError = cloudError ?? store.ui.cloudAuthLastError ?? status?.lastError,
                   !displayError.isEmpty {
                    Section {
                        OrbitSettingsFeedbackBanner(message: displayError, tone: .danger) {
                            cloudError = nil
                            store.ui.cloudAuthLastError = nil
                        }
                    }
                }

                switch state {
                case .signedOut:
                    signedOutSections
                    serverUrlSection
                case .locked:
                    lockedVaultSections
                    accountSignOutSection
                case .ready, .syncing, .error:
                    readyVaultSections
                    fleetNetworkAndHeadlessSection
                    accountSignOutSection
                }
            }
            .formStyle(.grouped)
        }
        .onAppear {
            if serverUrlInput.isEmpty, let override = status?.serverUrlOverride {
                serverUrlInput = override
            }
        }
        .onChange(of: status?.serverUrlOverride) { _, next in
            if serverUrlInput.isEmpty, let next {
                serverUrlInput = next
            }
        }
        .sheet(
            item: Binding(
                get: { exportedDeviceLinkUri.map { OrbitDeviceLinkQrBox(uri: $0) } },
                set: { exportedDeviceLinkUri = $0?.uri }
            )
        ) { box in
            deviceLinkQrSheet(uri: box.uri)
        }
        .sheet(isPresented: $showManualPassphraseSheet) {
            ManualPassphraseSetupSheet(store: store) { passphrase in
                try await submitManualPassphrase(passphrase)
                showManualPassphraseSheet = false
            } onCancel: {
                showManualPassphraseSheet = false
            }
        }
        .sheet(isPresented: $showSignOutSheet) {
            SignOutCloudSyncSheet { clearHosts in
                try await performSignOut(clearLocalHosts: clearHosts)
                showSignOutSheet = false
            } onCancel: {
                showSignOutSheet = false
            }
        }
    }

    // MARK: State 1 — Signed Out (Store-Persisted OAuth Device-Code Flow + Device-Link Import + Server URL)

    @ViewBuilder
    private var signedOutSections: some View {
        Section(OrbitL10n.tr("Zero-Knowledge Cloud Sync")) {
            if let flow = store.activeCloudAuthFlow {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        OrbitMacActivitySpinner(.compact)
                        Text(
                            OrbitL10n.fmt(
                                "Waiting for %@ verification…",
                                flow.provider == .google ? "Google" : "GitHub"
                            )
                        )
                        .fontWeight(.semibold)
                        Spacer()
                        CloudAuthCountdownBadge(ui: store.ui)
                    }

                    HStack(spacing: 8) {
                        Text(OrbitL10n.tr("Session Code"))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                        Text(flow.flowId)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        Spacer()
                        Button {
                            OrbitSettingsPasteboard.copy(flow.flowId)
                            store.showToast(OrbitL10n.tr("Copied session code"), style: .success)
                        } label: {
                            Label(OrbitL10n.tr("accounts.loginCopyCode", defaultValue: "Copy code"), systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }

                    Text(flow.authorizeUrl)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 8) {
                        Button {
                            if let url = OrbitSettingsURLGuard.validatedWebURL(flow.authorizeUrl) {
                                NSWorkspace.shared.open(url)
                            } else {
                                cloudError = OrbitL10n.tr("Blocked unsafe verification URL (only http/https URLs without credentials are allowed).")
                            }
                        } label: {
                            Label(OrbitL10n.tr("Open Verification URL"), systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(OrbitMacProminentCapsuleButtonStyle())

                        Button {
                            OrbitSettingsPasteboard.copy(flow.authorizeUrl)
                            store.showToast(OrbitL10n.tr("Copied verification URL"), style: .success)
                        } label: {
                            Text(OrbitL10n.tr("Copy URL"))
                        }
                        .controlSize(.small)

                        Spacer()

                        Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                            store.cancelCloudSyncAuthFlow()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
                .orbitSettingsScrollAnchor("settings.signInGithub", highlightedId: highlightedSettingId)
            } else {
                let isStartingAuth = store.ui.isStartingCloudAuthFlow
                let missingRequiredUrl = status?.serverConfigured == false
                    && serverUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                VStack(alignment: .leading, spacing: 10) {
                    Text(OrbitL10n.tr("Sync paired hosts, workspaces, and preferences across devices with client-side end-to-end encryption. Orbit Cloud never sees your vault key or pairing secrets."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)

                    if status?.serverConfigured == false {
                        TextField("https://orbit-cloud-sync.your-domain.workers.dev", text: $serverUrlInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { @MainActor in await startOAuthFlow(provider: .github) }
                        } label: {
                            if isStartingAuth {
                                OrbitMacActivitySpinner(.compact)
                            } else {
                                Label(OrbitL10n.tr("Continue with GitHub"), systemImage: "person.badge.key")
                            }
                        }
                        .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                        .disabled(isStartingAuth || missingRequiredUrl)
                        .orbitSettingsScrollAnchor("settings.signInGithub", highlightedId: highlightedSettingId)

                        Button {
                            Task { @MainActor in await startOAuthFlow(provider: .google) }
                        } label: {
                            Label(OrbitL10n.tr("Continue with Google"), systemImage: "globe")
                        }
                        .disabled(isStartingAuth || missingRequiredUrl)
                    }
                }
            }
        }
        .orbitSettingsScrollAnchor("settings.cloudSyncTitle", highlightedId: highlightedSettingId)

        Section(OrbitL10n.tr("Link From an Already Signed-In Device")) {
            DisclosureGroup(OrbitL10n.tr("Import Device-Link URI (`orbit://…`)"), isExpanded: $showDeviceLinkImport) {
                HStack(spacing: 8) {
                    SecureField("orbit://sync-link/…", text: $deviceLinkInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button {
                        Task { @MainActor in await importDeviceLink() }
                    } label: {
                        if isImportingDeviceLink {
                            OrbitMacActivitySpinner(.compact)
                        } else {
                            Text(OrbitL10n.tr("Link Device"))
                        }
                    }
                    .controlSize(.small)
                    .disabled(isImportingDeviceLink || deviceLinkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 4)
            }
        }
        .orbitSettingsScrollAnchor("settings.linkDeviceQr", highlightedId: highlightedSettingId)
    }

    // MARK: State 2 — Locked / Create E2EE Vault

    @ViewBuilder
    private var lockedVaultSections: some View {
        let isExistingVault = status?.remoteVaultExists == true
        let trimmedPass = passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedConfirm = confirmPassphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSubmit: Bool = {
            if isExistingVault || generatedRecoveryKey != nil {
                return !trimmedPass.isEmpty
            }
            return trimmedPass.count >= 6 && trimmedPass == trimmedConfirm
        }()

        Section(isExistingVault ? OrbitL10n.tr("Unlock Zero-Knowledge E2EE Vault") : OrbitL10n.tr("Create Zero-Knowledge E2EE Vault")) {
            LabeledContent(
                OrbitL10n.tr("Signed In As"),
                value: (status?.accountLogin?.isEmpty == false ? status?.accountLogin : status?.accountName) ?? "Orbit Cloud"
            )
            .orbitSettingsScrollAnchor("settings.signInGithub", highlightedId: highlightedSettingId)

            Text(
                isExistingVault
                    ? OrbitL10n.tr("Enter your E2EE vault passphrase or recovery key to decrypt synced hosts and preferences.")
                    : OrbitL10n.tr("Create a passphrase or generate a recovery key. This key encrypts your vault locally before upload.")
            )
            .font(.caption)
            .foregroundStyle(palette.fgMuted)

            SecureField(
                isExistingVault ? OrbitL10n.tr("Vault Passphrase or Recovery Key") : OrbitL10n.tr("New Vault Passphrase (min 6 chars)"),
                text: $passphraseInput
            )
            .textFieldStyle(.roundedBorder)

            if !isExistingVault && generatedRecoveryKey == nil {
                SecureField(OrbitL10n.tr("Confirm Vault Passphrase"), text: $confirmPassphraseInput)
                    .textFieldStyle(.roundedBorder)
                if !trimmedConfirm.isEmpty && trimmedConfirm != trimmedPass {
                    Text(OrbitL10n.tr("Passphrases do not match."))
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }
            }

            if let recovery = generatedRecoveryKey {
                HStack(spacing: 8) {
                    Text(recovery)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Button {
                        OrbitSettingsPasteboard.copySecret(recovery)
                        store.showToast(OrbitL10n.tr("Copied Recovery Key — save it in your password manager"), style: .success)
                    } label: {
                        Label(OrbitL10n.tr("Copy Key"), systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await unlockVaultWithPassphrase() }
                } label: {
                    if isUnlockingVault {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(isExistingVault ? OrbitL10n.tr("Unlock Vault") : OrbitL10n.tr("Create & Encrypt Vault"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isUnlockingVault || !canSubmit)

                if !isExistingVault {
                    Button {
                        Task { @MainActor in await generateRecoveryKeyForVault() }
                    } label: {
                        Label(OrbitL10n.tr("Generate Recovery Key"), systemImage: "key.fill")
                    }
                    .controlSize(.small)
                }

                Spacer()

                Button(OrbitL10n.tr("Sign Out"), role: .destructive) {
                    showSignOutSheet = true
                }
                .controlSize(.small)
            }
        }
        .orbitSettingsScrollAnchor("settings.cloudSyncAdvancedTitle", highlightedId: highlightedSettingId)
    }

    // MARK: State 3 — Ready / Syncing / Error

    @ViewBuilder
    private var readyVaultSections: some View {
        Section(OrbitL10n.tr("Zero-Knowledge Cloud Vault")) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.icloud.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(state == .error ? palette.danger : palette.direct)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(status?.accountLogin ?? status?.accountName ?? "Orbit Cloud")
                            .fontWeight(.semibold)
                        if let authProv = status?.authProvider, !authProv.isEmpty {
                            OrbitSettingsStatusBadge(text: authProv.capitalized, tone: .info)
                        }
                        OrbitSettingsStatusBadge(
                            text: cloudStateLabel(state),
                            tone: state == .error ? .danger : .success
                        )
                    }
                    Text(
                        "\(status?.syncedHostCount ?? 0) \(OrbitL10n.tr("hosts")) · \(status?.syncedProjectCount ?? 0) \(OrbitL10n.tr("projects")) · \(OrbitL10n.tr("Last synced")): \(formattedTimestamp(status?.lastSyncedAtMs))"
                    )
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                    Button {
                        Task { @MainActor in await syncNow() }
                    } label: {
                        if isSyncingNow || state == .syncing {
                            OrbitMacActivitySpinner(.compact)
                        } else {
                            Label(OrbitL10n.tr("Sync Now"), systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .disabled(isSyncingNow || state == .syncing)
                }
                .orbitSettingsScrollAnchor("settings.signInGithub", highlightedId: highlightedSettingId)

            if let summary = lastSyncSummary {
                OrbitSettingsFeedbackBanner(
                    message: OrbitL10n.fmt(
                        "Synced rev %llu (+%d hosts, %d updated, +%d projects)",
                        summary.vaultRevision,
                        Int(summary.hostsAdded),
                        Int(summary.hostsUpdated),
                        Int(summary.projectsAdded)
                    ),
                    tone: .success
                ) {
                    lastSyncSummary = nil
                }
            }

            Toggle(
                OrbitL10n.tr("Auto-Sync Vault Changes"),
                isOn: Binding(
                    get: { status?.autoSyncEnabled ?? true },
                    set: { enabled in
                        Task { @MainActor in await setAutoSync(enabled) }
                    }
                )
            )
            .orbitSettingsScrollAnchor("settings.cloudAutoSync", highlightedId: highlightedSettingId)
        }
        .orbitSettingsScrollAnchor("settings.cloudSyncTitle", highlightedId: highlightedSettingId)

        Section(OrbitL10n.tr("Link Another Device & Recovery")) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Link Device via QR Code"))
                        .fontWeight(.medium)
                    Text(OrbitL10n.tr("Scan on iOS, Android, HarmonyOS, or another Mac to sign in and transfer your E2EE vault key securely."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button {
                    Task { @MainActor in await exportDeviceLinkQr() }
                } label: {
                    if isExportingDeviceLink {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Label(OrbitL10n.tr("Show Device-Link QR"), systemImage: "qrcode")
                    }
                }
                .controlSize(.small)
                .disabled(isExportingDeviceLink)
            }
            .orbitSettingsScrollAnchor("settings.linkDeviceQr", highlightedId: highlightedSettingId)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Vault Unlock Mode"))
                        .fontWeight(.medium)
                    Text(
                        status?.instantUnlockEnabled == true
                            ? OrbitL10n.tr("Instant Unlock active (key protected in Keychain)")
                            : OrbitL10n.tr("Manual Passphrase required on new devices")
                    )
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                if status?.instantUnlockEnabled == true {
                    Button(OrbitL10n.tr("Require Manual Passphrase…")) {
                        showManualPassphraseSheet = true
                    }
                    .controlSize(.small)
                } else {
                    Button(OrbitL10n.tr("Enable Instant Unlock")) {
                        Task { @MainActor in await setManualPassphraseMode(requireManual: false) }
                    }
                    .controlSize(.small)
                }
            }
            .orbitSettingsScrollAnchor("settings.cloudSyncAdvancedTitle", highlightedId: highlightedSettingId)
        }
    }

    private var fleetNetworkAndHeadlessSection: some View {
        Section(OrbitL10n.tr("Fleet Networking & Headless Servers")) {
            VStack(alignment: .leading, spacing: 2) {
                Text(OrbitL10n.tr("Automatic Fleet Network"))
                    .fontWeight(.medium)
                Text(OrbitL10n.tr("E2EE Relay, SSH tunnels, and multi-hop Peer-Bridge automatically sync across signed-in devices so closed-LAN machines stay reachable."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.vertical, 2)
            .orbitSettingsScrollAnchor("settings.fleetNetworkTitle", highlightedId: highlightedSettingId)

            if let effectiveUrl = status?.effectiveServerUrl, !effectiveUrl.isEmpty {
                LabeledContent(OrbitL10n.tr("Cloud Sync Server")) {
                    Text(effectiveUrl)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Register Headless Servers"))
                        .fontWeight(.medium)
                    Text(OrbitL10n.tr("Run `orbit login` on remote Linux servers to register and pair them into your encrypted Cloud Sync vault automatically."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Text("orbit login")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .textSelection(.enabled)
                Button {
                    OrbitSettingsPasteboard.copy("orbit login")
                    store.showToast(OrbitL10n.tr("Copied `orbit login` command"), style: .success)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .controlSize(.small)
                .help(OrbitL10n.tr("Copy command"))
            }
            .padding(.vertical, 2)
            .orbitSettingsScrollAnchor("settings.cloudHeadless", highlightedId: highlightedSettingId)
        }
    }

    private var accountSignOutSection: some View {
        Section(OrbitL10n.tr("Account")) {
            HStack {
                Text(OrbitL10n.tr("Sign out of Orbit Cloud Sync on this Mac"))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(OrbitL10n.tr("Sign Out…"), role: .destructive) {
                    showSignOutSheet = true
                }
                .controlSize(.small)
            }
        }
    }

    private var serverUrlSection: some View {
        Section(OrbitL10n.tr("Self-Hosted Sync Server")) {
            DisclosureGroup(
                status?.effectiveServerUrl ?? OrbitL10n.tr("Default Orbit Cloud"),
                isExpanded: $showServerUrlEditor
            ) {
                HStack(spacing: 8) {
                    TextField("https://sync.example.com", text: $serverUrlInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button(OrbitL10n.tr("Save")) {
                        Task { @MainActor in await saveServerUrl(serverUrlInput) }
                    }
                    .controlSize(.small)
                    if status?.serverUrlOverride != nil {
                        Button(OrbitL10n.tr("Reset")) {
                            serverUrlInput = ""
                            Task { @MainActor in await saveServerUrl(nil) }
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private func deviceLinkQrSheet(uri: String) -> some View {
        VStack(spacing: 16) {
            HStack {
                Label(OrbitL10n.tr("Device-Link QR Code"), systemImage: "qrcode")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(OrbitL10n.tr("Done")) {
                    exportedDeviceLinkUri = nil
                }
                .keyboardShortcut(.cancelAction)
            }

            OrbitQRCodeView(payload: uri, size: 220, correctionLevel: "M", quietZone: 14, cornerRadius: 14)

            Text(OrbitL10n.tr("Scan this code from another Orbit device to transfer your Cloud Sync session and E2EE vault key. Keep this code private."))
                .font(.caption)
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            HStack(spacing: 8) {
                Button {
                    OrbitSettingsPasteboard.copySecret(uri)
                    store.showToast(OrbitL10n.tr("Copied Device-Link URI"), style: .success)
                } label: {
                    Label(OrbitL10n.tr("Copy Device-Link URI"), systemImage: "doc.on.doc")
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    // MARK: Async Cloud Sync FFI Operations

    private func startOAuthFlow(provider: FfiCloudAuthProvider) async {
        cloudError = nil
        let overrideUrl = serverUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        await store.startCloudSyncAuthFlow(
            provider: provider,
            serverUrlOverride: overrideUrl.isEmpty ? nil : overrideUrl,
            openBrowser: true
        )
    }

    private func importDeviceLink() async {
        guard let core = store.session?.core else { return }
        let uri = deviceLinkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return }
        isImportingDeviceLink = true
        cloudError = nil
        defer { isImportingDeviceLink = false }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncImportDeviceLinkUri(uri: uri)
            }
            lastSyncSummary = result
            deviceLinkInput = ""
            showDeviceLinkImport = false
            await store.reconcileAfterCloudSyncCompletion()
            store.showToast(OrbitL10n.tr("Device linked & vault synced"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func generateRecoveryKeyForVault() async {
        guard let core = store.session?.core else { return }
        let key = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.cloudSyncGeneratePassphrase()
        }
        generatedRecoveryKey = key
        passphraseInput = key
        confirmPassphraseInput = key
    }

    private func unlockVaultWithPassphrase() async {
        guard let core = store.session?.core else { return }
        let pass = passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pass.isEmpty else { return }
        isUnlockingVault = true
        cloudError = nil
        defer { isUnlockingVault = false }
        do {
            await store.seedLocalUiPreferencesIfUnset(core: core)
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncUnlockWithPassphrase(passphrase: pass)
            }
            lastSyncSummary = result
            passphraseInput = ""
            confirmPassphraseInput = ""
            generatedRecoveryKey = nil
            await store.reconcileAfterCloudSyncCompletion()
            store.showToast(OrbitL10n.tr("E2EE Cloud Vault unlocked"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func syncNow() async {
        guard let core = store.session?.core else { return }
        isSyncingNow = true
        cloudError = nil
        defer { isSyncingNow = false }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncNow()
            }
            lastSyncSummary = result
            await store.reconcileAfterCloudSyncCompletion()
            store.showToast(OrbitL10n.tr("Cloud Sync completed"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func setAutoSync(_ enabled: Bool) async {
        guard let core = store.session?.core else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncSetAutoSync(enabled: enabled)
            }
            store.cloudSyncStatus = updated
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportDeviceLinkQr() async {
        guard let core = store.session?.core else { return }
        isExportingDeviceLink = true
        cloudError = nil
        defer { isExportingDeviceLink = false }
        do {
            let uri = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncExportDeviceLinkUri()
            }
            exportedDeviceLinkUri = uri
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func submitManualPassphrase(_ passphrase: String) async throws {
        guard let core = store.session?.core else { return }
        let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try core.cloudSyncEnableManualPassphrase(passphrase: passphrase)
        }
        store.cloudSyncStatus = updated
        store.showToast(OrbitL10n.tr("Enabled manual vault passphrase"), style: .success)
    }

    private func setManualPassphraseMode(requireManual: Bool) async {
        guard let core = store.session?.core else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncSetManualPassphraseMode(requireManual: requireManual)
            }
            store.cloudSyncStatus = updated
            store.showToast(OrbitL10n.tr("Updated vault unlock mode"), style: .success)
        } catch {
            cloudError = error.localizedDescription
        }
    }

    private func saveServerUrl(_ raw: String?) async {
        guard let core = store.session?.core else { return }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed?.isEmpty == false) ? trimmed : nil
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncSetServerUrl(serverUrl: effective)
            }
            store.cloudSyncStatus = updated
            showServerUrlEditor = false
            store.showToast(OrbitL10n.tr("Updated Cloud Sync server URL"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func performSignOut(clearLocalHosts: Bool) async throws {
        guard let core = store.session?.core else { return }
        let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try core.cloudSyncLogout(clearLocalHosts: clearLocalHosts)
        }
        store.cloudSyncStatus = updated
        lastSyncSummary = nil
        if clearLocalHosts {
            await store.refreshFleetAndActiveStage()
        }
        store.showToast(OrbitL10n.tr("Signed out of Cloud Sync"), style: .info)
    }

    private func cloudStateLabel(_ state: FfiCloudSyncState) -> String {
        switch state {
        case .signedOut: return OrbitL10n.tr("Signed Out")
        case .locked: return OrbitL10n.tr("Locked")
        case .ready: return OrbitL10n.tr("Synced")
        case .syncing: return OrbitL10n.tr("Syncing…")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    private func formattedTimestamp(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return OrbitL10n.tr("Never") }
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        return DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short)
    }
}
