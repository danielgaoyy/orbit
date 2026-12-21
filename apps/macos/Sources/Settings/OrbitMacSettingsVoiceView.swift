import AppKit
import AVFoundation
import Foundation
import SwiftUI

// MARK: - 4. Voice Settings (Aligned 1:1 with Tauri: Enable, Microphone, Language, Auto-Speak)

struct OrbitMacSettingsVoiceView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var config = OrbitVoiceWireConfig()
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil

    @State private var micAuthStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var availableMics: [(id: String, name: String)] = []
    @State private var selectedMicId: String = UserDefaults.standard.string(forKey: "orbit.voice.micId") ?? "default"

    private static let supportedLanguages: [(code: String, label: String)] = [
        ("auto", "Auto-Detect"),
        ("en", "English"),
        ("zh", "中文 (Chinese)"),
        ("ja", "日本語 (Japanese)"),
        ("ko", "한국어 (Korean)"),
        ("es", "Español"),
        ("fr", "Français"),
        ("de", "Deutsch"),
    ]

    private var effectiveHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: effectiveHostId, store: store)
    }

    private var isHostOnline: Bool {
        OrbitSettingsHostScope.isHostOnline(effectiveHostId, store: store)
    }

    private var cachedHostVoiceJson: String {
        guard let id = effectiveHostId else { return "" }
        return store.voiceConfigJsonByHost[id] ?? ""
    }

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                if let errorMessage {
                    Section {
                        OrbitSettingsFeedbackBanner(message: errorMessage, tone: .danger) {
                            self.errorMessage = nil
                        }
                    }
                }

                voiceSection
            }
            .formStyle(.grouped)
        }
        .onAppear {
            micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            refreshMicrophones()
            if !cachedHostVoiceJson.isEmpty {
                decodeVoiceSnapshot(cachedHostVoiceJson)
            }
        }
        .task(id: "\(isSettingsVisible)::\(effectiveHostId ?? "")::\(isHostOnline)") {
            guard isSettingsVisible else { return }
            await reloadVoiceConfigFromHost()
        }
        .onChange(of: cachedHostVoiceJson) { _, next in
            if !next.isEmpty, !isSaving {
                decodeVoiceSnapshot(next)
            }
        }
    }

    // MARK: Voice Configuration (4 Canonical Tauri Settings)

    private var voiceSection: some View {
        Section(OrbitL10n.tr("Voice")) {
            if !isHostOnline {
                Text(OrbitL10n.tr("Connect a host to configure voice settings."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            }

            Toggle(
                OrbitL10n.tr("Enable Voice Mode"),
                isOn: Binding(
                    get: { config.enabled },
                    set: { enabled in
                        config.enabled = enabled
                        Task { @MainActor in await saveVoiceConfig() }
                    }
                )
            )
            .disabled(!isHostOnline || isSaving)
            .orbitSettingsScrollAnchor("voice.enableTitle", highlightedId: highlightedSettingId)

            HStack(spacing: 10) {
                Picker(
                    OrbitL10n.tr("Input Microphone"),
                    selection: Binding(
                        get: { selectedMicId },
                        set: { next in
                            selectedMicId = next
                            UserDefaults.standard.set(next, forKey: "orbit.voice.micId")
                        }
                    )
                ) {
                    Text(OrbitL10n.tr("System Default Microphone")).tag("default")
                    ForEach(availableMics, id: \.id) { mic in
                        Text(mic.name).tag(mic.id)
                    }
                }
                .disabled(!isHostOnline || !config.enabled)

                if micAuthStatus == .notDetermined {
                    Button(OrbitL10n.tr("Grant Permission…")) {
                        requestMicrophoneAccess()
                    }
                    .controlSize(.small)
                } else if micAuthStatus == .denied || micAuthStatus == .restricted {
                    Button(OrbitL10n.tr("Open Privacy Settings…")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }
            .orbitSettingsScrollAnchor("voice.microphoneTitle", highlightedId: highlightedSettingId)

            Picker(
                OrbitL10n.tr("Dictation Language"),
                selection: Binding(
                    get: { config.language },
                    set: { lang in
                        config.language = lang
                        Task { @MainActor in await saveVoiceConfig() }
                    }
                )
            ) {
                ForEach(Self.supportedLanguages, id: \.code) { item in
                    Text(item.code == "auto" ? OrbitL10n.tr(item.label) : item.label).tag(item.code)
                }
            }
            .disabled(!isHostOnline || !config.enabled || isSaving)
            .orbitSettingsScrollAnchor("voice.languageTitle", highlightedId: highlightedSettingId)

            Toggle(
                OrbitL10n.tr("Auto-Speak Assistant Replies"),
                isOn: Binding(
                    get: { config.auto_speak_responses },
                    set: { autoSpeak in
                        config.auto_speak_responses = autoSpeak
                        if autoSpeak && config.tts_backend == "disabled" {
                            config.tts_backend = "system_native"
                        }
                        Task { @MainActor in await saveVoiceConfig() }
                    }
                )
            )
            .disabled(!isHostOnline || !config.enabled || isSaving)
            .orbitSettingsScrollAnchor("voice.autoSpeakTitle", highlightedId: highlightedSettingId)
        }
    }

    // MARK: Helpers & Actions

    private func refreshMicrophones() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        availableMics = session.devices.map { ($0.uniqueID, $0.localizedName) }
        if selectedMicId != "default" && !availableMics.contains(where: { $0.id == selectedMicId }) {
            selectedMicId = "default"
        }
    }

    private func requestMicrophoneAccess() {
        guard let desc = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = OrbitL10n.tr("Microphone permission requires NSMicrophoneUsageDescription in Orbit.app Info.plist.")
            return
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                micAuthStatus = granted ? .authorized : .denied
                refreshMicrophones()
            }
        }
    }

    private func reloadVoiceConfigFromHost() async {
        guard isHostOnline,
              let capturedHostId = effectiveHostId,
              let desktop = store.session?.desktop else {
            if !cachedHostVoiceJson.isEmpty {
                decodeVoiceSnapshot(cachedHostVoiceJson)
            }
            return
        }
        errorMessage = nil
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getVoiceConfigJson(hostId: capturedHostId)
            }
            store.voiceConfigJsonByHost[capturedHostId] = json
            guard isCurrentHost(capturedHostId) else { return }
            decodeVoiceSnapshot(json)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func decodeVoiceSnapshot(_ json: String) {
        guard let data = json.data(using: .utf8) else { return }
        if let state = try? JSONDecoder().decode(OrbitVoiceWireState.self, from: data) {
            config = state.config
        } else if let direct = try? JSONDecoder().decode(OrbitVoiceWireConfig.self, from: data) {
            config = direct
        }
    }

    private func saveVoiceConfig() async {
        guard let capturedHostId = effectiveHostId,
              let desktop = store.session?.desktop else { return }
        isSaving = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSaving = false
            }
        }
        do {
            let data = try JSONEncoder().encode(config)
            let payload = String(decoding: data, as: UTF8.self)
            let updatedJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateVoiceConfigJson(hostId: capturedHostId, configJson: payload)
            }
            store.voiceConfigJsonByHost[capturedHostId] = updatedJson
            guard isCurrentHost(capturedHostId) else { return }
            decodeVoiceSnapshot(updatedJson)
            store.showToast(OrbitL10n.tr("Updated Voice configuration"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
