import AppKit
import Foundation
import SwiftUI

// MARK: - Isolated 1Hz OAuth Countdown Leaf View (Zero Form Re-Diff Blast Radius)

struct CloudAuthCountdownBadge: View {
    @Bindable var ui: OrbitMacUIState

    var body: some View {
        let remaining = ui.cloudAuthRemainingSeconds
        let clamped = max(0, remaining)
        OrbitSettingsStatusBadge(
            text: String(format: "%d:%02d", clamped / 60, clamped % 60),
            tone: clamped < 60 ? .warning : .info
        )
    }
}

// MARK: - Secure Manual Passphrase Sheet (SecureField + Eye Toggle + Zero Data Loss)

struct ManualPassphraseSetupSheet: View {
    @Bindable var store: OrbitMacAppStore
    let onSave: @MainActor (String) async throws -> Void
    let onCancel: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var draft: String = ""
    @State private var confirmDraft: String = ""
    @State private var isRevealed: Bool = false
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedConfirm: String {
        confirmDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isValid: Bool {
        trimmedDraft.count >= 6 && trimmedDraft == trimmedConfirm
    }

    var body: some View {
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Set Manual Vault Passphrase / Recovery Key"))
                .font(.system(size: 15, weight: .semibold))
            Text(OrbitL10n.tr("Save this passphrase in your password manager. Losing it permanently locks future devices out of your encrypted cloud vault."))
                .font(.caption)
                .foregroundStyle(palette.fgMuted)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            HStack(spacing: 8) {
                Group {
                    if isRevealed {
                        TextField(OrbitL10n.tr("Passphrase / Recovery Key (min 6 chars)"), text: $draft)
                    } else {
                        SecureField(OrbitL10n.tr("Passphrase / Recovery Key (min 6 chars)"), text: $draft)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))

                Button {
                    isRevealed.toggle()
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                }
                .help(isRevealed ? OrbitL10n.tr("Hide passphrase") : OrbitL10n.tr("Show passphrase"))

                Button {
                    OrbitSettingsPasteboard.copySecret(trimmedDraft)
                    store.showToast(OrbitL10n.tr("Copied Recovery Key"), style: .success)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .disabled(trimmedDraft.isEmpty)
            }

            Group {
                if isRevealed {
                    TextField(OrbitL10n.tr("Confirm Passphrase"), text: $confirmDraft)
                } else {
                    SecureField(OrbitL10n.tr("Confirm Passphrase"), text: $confirmDraft)
                }
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))

            if !trimmedConfirm.isEmpty && trimmedConfirm != trimmedDraft {
                Text(OrbitL10n.tr("Passphrases do not match."))
                    .font(.caption)
                    .foregroundStyle(palette.danger)
            }

            HStack {
                Button(OrbitL10n.tr("Generate New Key")) {
                    Task { @MainActor in await populateGeneratedPassphrase(force: true) }
                }
                .disabled(isSaving)

                Spacer()

                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)

                Button {
                    let candidate = trimmedDraft
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(candidate)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Enable Manual Passphrase"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(!isValid || isSaving)
            }
        }
        .padding(20)
        .frame(width: 470)
        .orbitSheetBackdropDismissDisabled(isSaving)
        .task {
            await populateGeneratedPassphrase(force: false)
        }
        .onDisappear {
            draft = ""
            confirmDraft = ""
        }
    }

    private func populateGeneratedPassphrase(force: Bool = false) async {
        if !force {
            guard draft.isEmpty && confirmDraft.isEmpty else { return }
        }
        guard let core = store.session?.core else { return }
        let key = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.cloudSyncGeneratePassphrase()
        }
        guard !Task.isCancelled else { return }
        if !force {
            guard draft.isEmpty && confirmDraft.isEmpty else { return }
        }
        draft = key
        confirmDraft = key
    }
}

struct SignOutCloudSyncSheet: View {
    let onSignOut: @MainActor (Bool) async throws -> Void
    let onCancel: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var clearLocalHosts: Bool = false
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    var body: some View {
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Sign Out of Cloud Sync"))
                .font(.system(size: 15, weight: .semibold))
            Text(OrbitL10n.tr("Your encrypted remote vault remains intact. You can sign back in on this Mac at any time."))
                .font(.caption)
                .foregroundStyle(palette.fgMuted)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Toggle(OrbitL10n.tr("Also remove synced hosts from this Mac"), isOn: $clearLocalHosts)
                .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button(role: .destructive) {
                    let shouldClear = clearLocalHosts
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSignOut(shouldClear)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Sign Out"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle(tint: palette.danger))
                .disabled(isSaving)
            }
        }
        .padding(20)
        .frame(width: 410)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }
}

struct OrbitDeviceLinkQrBox: Identifiable {
    var id: String { uri }
    let uri: String
}
