import AppKit
import AVFoundation
import Foundation
import SwiftUI

// MARK: - 4. Structured Voice Settings (AVCaptureDevice Mic Picker, STT/Whisper/OpenAI, TTS/Kokoro/OpenAI)

struct OrbitMacSettingsVoiceView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    private static let selectedMicDefaultsKey = "orbit.macos.voiceInputDeviceId"

    @State private var config = OrbitVoiceWireConfig()
    @State private var models: [OrbitVoiceModelDescriptor] = []
    @State private var isSaving: Bool = false
    @State private var busyModelId: String? = nil
    @State private var pendingDeleteModel: OrbitVoiceModelDescriptor? = nil
    @State private var errorMessage: String? = nil

    @State private var availableMics: [(id: String, name: String)] = []
    @State private var selectedMicId: String = UserDefaults.standard.string(forKey: "orbit.macos.voiceInputDeviceId") ?? "default"
    @State private var micAuthStatus: AVAuthorizationStatus = .notDetermined

    @State private var availableVoices: [OrbitSystemVoiceOption] = []
    @State private var ttsPreviewPlayer = OrbitSettingsTtsPreviewPlayer()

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
        store.voiceConfigJson(forHostId: effectiveHostId)
    }

    private var ttsEnabled: Bool {
        config.tts_backend != "disabled"
    }

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                if let errorMessage {
                    Section {
                        OrbitSettingsFeedbackBanner(
                            message: errorMessage,
                            tone: .danger,
                            onRetry: { Task { @MainActor in await reloadVoiceConfigFromHost() } },
                            onDismiss: { self.errorMessage = nil }
                        )
                    }
                }

                Section(OrbitL10n.tr("Voice Dictation & Microphone")) {
                    Toggle(
                        OrbitL10n.tr("Enable Host Voice Dictation & Commands"),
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

                    Picker(OrbitL10n.tr("Input Microphone"), selection: $selectedMicId) {
                        Text(OrbitL10n.tr("System Default Microphone")).tag("default")
                        ForEach(availableMics, id: \.id) { mic in
                            Text(mic.name).tag(mic.id)
                        }
                    }
                    .onChange(of: selectedMicId) { _, next in
                        UserDefaults.standard.set(next, forKey: Self.selectedMicDefaultsKey)
                    }
                    .orbitSettingsScrollAnchor("voice.microphoneTitle", highlightedId: highlightedSettingId)

                    HStack {
                        LabeledContent(OrbitL10n.tr("Microphone Access"), value: micPermissionLabel)
                        if micAuthStatus == .notDetermined {
                            Button(OrbitL10n.tr("Allow Microphone…")) {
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
                }

                sttSection
                ttsSection

                if !models.isEmpty {
                    hostVoiceModelsSection
                }
            }
            .formStyle(.grouped)
        }
        .onAppear {
            refreshMicrophones()
            micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if !cachedHostVoiceJson.isEmpty {
                decodeVoiceSnapshot(cachedHostVoiceJson)
            }
        }
        .onChange(of: cachedHostVoiceJson) { _, nextJson in
            if !nextJson.isEmpty && !isSaving {
                decodeVoiceSnapshot(nextJson)
            }
        }
        .onChange(of: isSettingsVisible) { _, visible in
            if !visible {
                ttsPreviewPlayer.stop()
            }
        }
        .onChange(of: effectiveHostId) { _, _ in
            ttsPreviewPlayer.stop()
        }
        .onDisappear {
            ttsPreviewPlayer.stop()
        }
        .task {
            await loadSystemVoices()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            refreshMicrophones()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            refreshMicrophones()
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Local Voice Model?"),
            isPresented: Binding(
                get: { pendingDeleteModel != nil },
                set: { if !$0 { pendingDeleteModel = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let model = pendingDeleteModel {
                Button(OrbitL10n.tr("Delete Model"), role: .destructive) {
                    let targetId = model.id
                    pendingDeleteModel = nil
                    Task { @MainActor in await deleteVoiceModel(targetId) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDeleteModel = nil
            }
        } message: {
            if let model = pendingDeleteModel {
                Text(
                    OrbitL10n.fmt(
                        "\"%@\" will be removed from this host and must be downloaded again if needed.",
                        model.name
                    )
                )
            }
        }
    }

    // MARK: Speech-to-Text (STT)

    private var sttSection: some View {
        Section(OrbitL10n.tr("Speech-to-Text (STT)")) {
            Picker(
                OrbitL10n.tr("STT Engine"),
                selection: Binding(
                    get: { config.stt_backend },
                    set: { backend in
                        config.stt_backend = backend
                        if backend == "open_ai_compatible" {
                            if config.stt_model_id.isEmpty || config.stt_model_id.hasPrefix("whisper-") || config.stt_model_id.hasPrefix("sensevoice") {
                                config.stt_model_id = "whisper-1"
                            }
                        } else if let validModelId = sttModelOptions(for: backend).first?.id
                            ?? OrbitVoiceModelCatalog.canonicalSttModelId(for: backend) {
                            config.stt_model_id = validModelId
                        }
                        Task { @MainActor in await saveVoiceConfig() }
                    }
                )
            ) {
                Text(OrbitL10n.tr("On-Device Apple Speech")).tag("system_client_fallback")
                Text(OrbitL10n.tr("Host Local Whisper")).tag("local_whisper")
                Text(OrbitL10n.tr("Host Local SenseVoice")).tag("local_sense_voice")
                Text(OrbitL10n.tr("OpenAI-Compatible API")).tag("open_ai_compatible")
            }
            .disabled(!isHostOnline || !config.enabled)

            if config.stt_backend == "local_whisper" || config.stt_backend == "local_sense_voice" {
                let options = sttModelOptions(for: config.stt_backend)
                Picker(
                    config.stt_backend == "local_sense_voice"
                        ? OrbitL10n.tr("SenseVoice Model")
                        : OrbitL10n.tr("Whisper Model"),
                    selection: Binding(
                        get: {
                            if options.contains(where: { $0.id == config.stt_model_id }) {
                                return config.stt_model_id
                            }
                            return options.first?.id
                                ?? OrbitVoiceModelCatalog.canonicalSttModelId(for: config.stt_backend)
                                ?? config.stt_model_id
                        },
                        set: { model in
                            config.stt_model_id = model
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    )
                ) {
                    ForEach(options, id: \.id) { option in
                        Text(option.label).tag(option.id)
                    }
                }
                .disabled(!isHostOnline || !config.enabled)
            } else if config.stt_backend == "open_ai_compatible" {
                openAiEndpointFields
                LabeledContent(OrbitL10n.tr("STT Model ID")) {
                    TextField("whisper-1", text: $config.stt_model_id)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: 260)
                        .onSubmit {
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                }
                .disabled(!isHostOnline || !config.enabled)

                HStack {
                    Spacer()
                    Button(OrbitL10n.tr("Save OpenAI STT Settings")) {
                        Task { @MainActor in await saveVoiceConfig() }
                    }
                    .controlSize(.small)
                    .disabled(!isHostOnline || !config.enabled || isSaving)
                }
            }

            Picker(
                OrbitL10n.tr("Recognition Language"),
                selection: Binding(
                    get: { config.language ?? "auto" },
                    set: { lang in
                        config.language = (lang == "auto") ? nil : lang
                        Task { @MainActor in await saveVoiceConfig() }
                    }
                )
            ) {
                Text(OrbitL10n.tr("Auto-Detect")).tag("auto")
                Text("English").tag("en")
                Text("简体中文").tag("zh")
                Text("日本語").tag("ja")
            }
            .disabled(!isHostOnline || !config.enabled)
            .orbitSettingsScrollAnchor("voice.languageTitle", highlightedId: highlightedSettingId)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(OrbitL10n.tr("Silence Timeout"))
                    Spacer()
                    Text("\(config.silence_hangover_ms) ms")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }
                Slider(
                    value: Binding(
                        get: { Double(config.silence_hangover_ms) },
                        set: { config.silence_hangover_ms = Int($0.rounded()) }
                    ),
                    in: 300...2500,
                    step: 50,
                    onEditingChanged: { editing in
                        if !editing {
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    }
                )
                .disabled(!isHostOnline || !config.enabled)
            }
        }
    }

    // MARK: Text-to-Speech (TTS)

    private var ttsSection: some View {
        Section(OrbitL10n.tr("Text-to-Speech (TTS)")) {
            Toggle(
                OrbitL10n.tr("Enable Text-to-Speech"),
                isOn: Binding(
                    get: { ttsEnabled },
                    set: { on in
                        config.tts_backend = on ? "system_native" : "disabled"
                        if !on { config.auto_speak_responses = false }
                        Task { @MainActor in await saveVoiceConfig() }
                    }
                )
            )
            .disabled(!isHostOnline || !config.enabled)

            if ttsEnabled {
                Picker(
                    OrbitL10n.tr("TTS Engine"),
                    selection: Binding(
                        get: { config.tts_backend },
                        set: { backend in
                            config.tts_backend = backend
                            let currentVoice = (config.voice_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            let isAppleVoice = currentVoice.hasPrefix("com.apple.")
                            let isKokoroVoice = OrbitVoiceModelCatalog.kokoroPresetVoices.contains(where: { $0.id == currentVoice })
                                || currentVoice.hasPrefix("af_")
                                || currentVoice.hasPrefix("am_")
                                || currentVoice.hasPrefix("bf_")
                                || currentVoice.hasPrefix("bm_")
                                || currentVoice.hasPrefix("zf_")
                                || currentVoice.hasPrefix("jf_")

                            if backend == "system_native" {
                                if !currentVoice.isEmpty
                                    && !isAppleVoice
                                    && !availableVoices.contains(where: { $0.id == currentVoice }) {
                                    config.voice_id = nil
                                }
                            } else if backend == "local_kokoro" {
                                if currentVoice.isEmpty || isAppleVoice || !isKokoroVoice {
                                    config.voice_id = "af_heart"
                                }
                                if config.tts_model_id.isEmpty
                                    || config.tts_model_id == "tts-1"
                                    || config.tts_model_id == "tts-1-hd"
                                    || config.tts_model_id == "gpt-4o-mini-tts" {
                                    config.tts_model_id = kokoroModelOptions.first?.id ?? "kokoro-82m-q8"
                                }
                            } else if backend == "open_ai_compatible" {
                                if currentVoice.isEmpty || isAppleVoice || isKokoroVoice {
                                    config.voice_id = "alloy"
                                }
                                if config.tts_model_id.isEmpty || config.tts_model_id.hasPrefix("kokoro") {
                                    config.tts_model_id = "gpt-4o-mini-tts"
                                }
                            }
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    )
                ) {
                    Text(OrbitL10n.tr("macOS System Native")).tag("system_native")
                    Text(OrbitL10n.tr("Host Local Kokoro")).tag("local_kokoro")
                    Text(OrbitL10n.tr("OpenAI-Compatible API")).tag("open_ai_compatible")
                }
                .disabled(!isHostOnline || !config.enabled)

                if config.tts_backend == "system_native" {
                    Picker(
                        OrbitL10n.tr("macOS System Voice"),
                        selection: Binding(
                            get: { config.voice_id ?? "" },
                            set: { voiceId in
                                config.voice_id = voiceId.isEmpty ? nil : voiceId
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("System Default Voice")).tag("")
                        if let currentVoiceId = config.voice_id,
                           !currentVoiceId.isEmpty,
                           !availableVoices.contains(where: { $0.id == currentVoiceId }) {
                            Text(currentVoiceId).tag(currentVoiceId)
                        }
                        ForEach(availableVoices) { voice in
                            Text("\(voice.name) (\(voice.language))").tag(voice.id)
                        }
                    }
                    .disabled(!isHostOnline || !config.enabled)
                } else if config.tts_backend == "local_kokoro" {
                    let options = kokoroModelOptions
                    Picker(
                        OrbitL10n.tr("Kokoro Model"),
                        selection: Binding(
                            get: {
                                if options.contains(where: { $0.id == config.tts_model_id }) {
                                    return config.tts_model_id
                                }
                                return options.first?.id ?? "kokoro-82m-q8"
                            },
                            set: { modelId in
                                config.tts_model_id = modelId
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        )
                    ) {
                        ForEach(options, id: \.id) { opt in
                            Text(opt.label).tag(opt.id)
                        }
                    }
                    .disabled(!isHostOnline || !config.enabled)

                    Picker(
                        OrbitL10n.tr("Kokoro Voice"),
                        selection: Binding(
                            get: {
                                let current = config.voice_id ?? ""
                                if current.isEmpty || current.hasPrefix("com.apple.voice.") {
                                    return "af_heart"
                                }
                                return current
                            },
                            set: { voiceId in
                                config.voice_id = voiceId
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        )
                    ) {
                        ForEach(OrbitVoiceModelCatalog.kokoroPresetVoices, id: \.id) { voice in
                            Text(voice.label).tag(voice.id)
                        }
                        if let custom = config.voice_id,
                           !custom.isEmpty,
                           !custom.hasPrefix("com.apple.voice."),
                           !OrbitVoiceModelCatalog.kokoroPresetVoices.contains(where: { $0.id == custom }) {
                            Text(custom).tag(custom)
                        }
                    }
                    .disabled(!isHostOnline || !config.enabled)
                } else if config.tts_backend == "open_ai_compatible" {
                    if config.stt_backend != "open_ai_compatible" {
                        openAiEndpointFields
                    }
                    LabeledContent(OrbitL10n.tr("TTS Model ID")) {
                        TextField("gpt-4o-mini-tts", text: $config.tts_model_id)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: 260)
                            .onSubmit {
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                    }
                    .disabled(!isHostOnline || !config.enabled)

                    LabeledContent(OrbitL10n.tr("Voice ID")) {
                        TextField(
                            "alloy",
                            text: Binding(
                                get: { config.voice_id ?? "" },
                                set: { config.voice_id = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: 260)
                        .onSubmit {
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    }
                    .disabled(!isHostOnline || !config.enabled)

                    HStack {
                        Spacer()
                        Button(OrbitL10n.tr("Save OpenAI TTS Settings")) {
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                        .controlSize(.small)
                        .disabled(!isHostOnline || !config.enabled || isSaving)
                    }
                }

                Toggle(
                    OrbitL10n.tr("Auto-Speak Assistant Replies"),
                    isOn: Binding(
                        get: { config.auto_speak_responses },
                        set: { autoSpeak in
                            config.auto_speak_responses = autoSpeak
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    )
                )
                .disabled(!isHostOnline || !config.enabled)
                .orbitSettingsScrollAnchor("voice.autoSpeakTitle", highlightedId: highlightedSettingId)

                HStack {
                    Button {
                        if ttsPreviewPlayer.isSpeaking {
                            ttsPreviewPlayer.stop()
                        } else {
                            let sample = OrbitL10n.tr("Orbit voice synthesis is ready on this Mac.")
                            ttsPreviewPlayer.preview(
                                text: sample,
                                ttsBackend: config.tts_backend,
                                language: config.language,
                                voiceId: config.voice_id,
                                hostId: isHostOnline ? effectiveHostId : nil,
                                desktop: store.session?.desktop
                            )
                        }
                    } label: {
                        Label(
                            ttsPreviewPlayer.isSpeaking ? OrbitL10n.tr("Stop Test") : OrbitL10n.tr("Test TTS"),
                            systemImage: ttsPreviewPlayer.isSpeaking ? "stop.fill" : "speaker.wave.2.fill"
                        )
                    }
                    .controlSize(.small)

                    Spacer()

                    if isSaving {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var openAiEndpointFields: some View {
        LabeledContent(OrbitL10n.tr("OpenAI Endpoint URL")) {
            TextField(
                "https://api.openai.com/v1",
                text: Binding(
                    get: { config.openai_endpoint_url ?? "" },
                    set: { next in
                        let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        config.openai_endpoint_url = trimmed.isEmpty ? nil : next
                    }
                )
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .frame(maxWidth: 320)
            .onSubmit {
                Task { @MainActor in await saveVoiceConfig() }
            }
        }
        .disabled(!isHostOnline || !config.enabled)

        LabeledContent(OrbitL10n.tr("API Key Env Var")) {
            TextField(
                "OPENAI_API_KEY",
                text: Binding(
                    get: { config.openai_api_key_env ?? "" },
                    set: { next in
                        let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        config.openai_api_key_env = trimmed.isEmpty ? nil : trimmed
                    }
                )
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .frame(maxWidth: 260)
            .onSubmit {
                Task { @MainActor in await saveVoiceConfig() }
            }
        }
        .disabled(!isHostOnline || !config.enabled)
    }

    private var hostVoiceModelsSection: some View {
        Section(OrbitL10n.tr("Host Voice Models")) {
            ForEach(models) { model in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(model.name).fontWeight(.medium)
                            OrbitSettingsStatusBadge(text: model.kind.uppercased(), tone: .neutral)
                            if model.installed {
                                OrbitSettingsStatusBadge(text: OrbitL10n.tr("Installed"), tone: .success)
                            }
                        }
                        Text(ByteCountFormatter.string(fromByteCount: Int64(min(model.size_bytes, UInt64(Int64.max))), countStyle: .file))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Spacer()
                    if model.installed {
                        Button(role: .destructive) {
                            pendingDeleteModel = model
                        } label: {
                            if busyModelId == model.id {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(OrbitL10n.tr("Delete"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(busyModelId != nil)
                    } else {
                        Button {
                            Task { @MainActor in await downloadVoiceModel(model.id) }
                        } label: {
                            if busyModelId == model.id {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(OrbitL10n.tr("Download"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(busyModelId != nil)
                    }
                }
            }
        }
    }

    // MARK: Helpers & Actions

    private var micPermissionLabel: String {
        switch micAuthStatus {
        case .authorized: return OrbitL10n.tr("Authorized")
        case .denied: return OrbitL10n.tr("Denied")
        case .restricted: return OrbitL10n.tr("Restricted")
        case .notDetermined: return OrbitL10n.tr("Not Requested")
        @unknown default: return OrbitL10n.tr("Unknown")
        }
    }

    private var kokoroModelOptions: [(id: String, label: String)] {
        let daemonTts = models
            .filter { $0.kind.lowercased() == "tts" && $0.id.lowercased().contains("kokoro") }
            .map { model in
                let suffix = model.installed ? "" : " (\(OrbitL10n.tr("Not Installed")))"
                return (id: model.id, label: "\(model.name)\(suffix)")
            }
        if !daemonTts.isEmpty {
            return daemonTts
        }
        return [("kokoro-82m-q8", "Kokoro 82M Q8")]
    }

    private func sttModelOptions(for backend: String) -> [(id: String, label: String)] {
        let daemonMatches = models
            .filter { OrbitVoiceModelCatalog.modelMatchesSttBackend($0, backend: backend) }
            .map { model in
                let suffix = model.installed ? "" : " (\(OrbitL10n.tr("Not Installed")))"
                return (id: model.id, label: "\(model.name)\(suffix)")
            }
        if !daemonMatches.isEmpty {
            return daemonMatches
        }
        switch backend {
        case "local_whisper":
            return [("whisper-base-q5", "Whisper multilingual base Q5_1")]
        case "local_sense_voice":
            return [("sensevoice-small-int8", "SenseVoice Small INT8")]
        default:
            return []
        }
    }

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

    private func loadSystemVoices() async {
        let loaded: [OrbitSystemVoiceOption] = await Task.detached(priority: .utility) {
            let preferredLangs = ["en", "zh", "ja"]
            return AVSpeechSynthesisVoice.speechVoices()
                .filter { voice in
                    preferredLangs.contains(where: { voice.language.lowercased().hasPrefix($0) })
                }
                .map { OrbitSystemVoiceOption(id: $0.identifier, name: $0.name, language: $0.language) }
                .sorted { lhs, rhs in
                    if lhs.language != rhs.language {
                        return lhs.language < rhs.language
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
        }.value
        guard !Task.isCancelled else { return }
        availableVoices = loaded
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
            models = state.models ?? []
        } else if let direct = try? JSONDecoder().decode(OrbitVoiceWireConfig.self, from: data) {
            config = direct
        }
    }

    private func saveVoiceConfig() async {
        guard let capturedHostId = effectiveHostId,
              let desktop = store.session?.desktop else { return }
        var normalized = config
        if let url = normalized.openai_endpoint_url?.trimmingCharacters(in: .whitespacesAndNewlines) {
            normalized.openai_endpoint_url = url.isEmpty ? nil : url
        }
        if let env = normalized.openai_api_key_env?.trimmingCharacters(in: .whitespacesAndNewlines) {
            normalized.openai_api_key_env = env.isEmpty ? nil : env
        }
        config = normalized

        isSaving = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSaving = false
            }
        }
        do {
            let data = try JSONEncoder().encode(normalized)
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

    private func downloadVoiceModel(_ modelId: String) async {
        guard let capturedHostId = effectiveHostId, let desktop = store.session?.desktop else { return }
        busyModelId = modelId
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                busyModelId = nil
            }
        }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.downloadVoiceModelJson(hostId: capturedHostId, modelId: modelId)
            }
            store.voiceConfigJsonByHost[capturedHostId] = updated
            guard isCurrentHost(capturedHostId) else { return }
            decodeVoiceSnapshot(updated)
            store.showToast(OrbitL10n.fmt("Downloaded voice model %@", modelId), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func deleteVoiceModel(_ modelId: String) async {
        guard let capturedHostId = effectiveHostId, let desktop = store.session?.desktop else { return }
        busyModelId = modelId
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                busyModelId = nil
            }
        }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteVoiceModelJson(hostId: capturedHostId, modelId: modelId)
            }
            store.voiceConfigJsonByHost[capturedHostId] = updated
            guard isCurrentHost(capturedHostId) else { return }
            decodeVoiceSnapshot(updated)
            store.showToast(OrbitL10n.fmt("Removed voice model %@", modelId), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }
}
