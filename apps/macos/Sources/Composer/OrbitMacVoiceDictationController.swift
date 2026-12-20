import AppKit
import AVFoundation
import Foundation
import Observation
import Speech

// MARK: - Native macOS Voice Dictation & Speech Playback Controller

@MainActor
@Observable
public final class OrbitMacVoiceDictationController {
    nonisolated public static let targetSampleRateHz: UInt32 = 16_000

    /// Bound `(hostId, agentId, draftKey)` target captured at `startRecording()` so async STT
    /// responses never inject text, submit prompts, or approve/deny permissions into a different tab.
    public struct RecordingScope: Equatable, Sendable {
        public let hostId: String?
        public let agentId: String?
        public let draftKey: String

        public init(hostId: String?, agentId: String?, draftKey: String) {
            self.hostId = hostId
            self.agentId = agentId
            self.draftKey = draftKey
        }
    }

    public static func currentScope(for store: OrbitMacAppStore) -> RecordingScope {
        let hostId = store.activeScope?.hostId
            ?? store.activeComposerHostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        return RecordingScope(
            hostId: hostId,
            agentId: store.activeScope?.agentId,
            draftKey: store.composer.activeDraftKey
        )
    }

    public internal(set) var isStartingRecording: Bool = false
    public internal(set) var isRecording: Bool = false
    public internal(set) var isTranscribing: Bool = false
    public internal(set) var isSpeaking: Bool = false
    /// Live RMS audio level (`0...1`) driving the subtle waveform bars inside the Composer.
    public internal(set) var audioLevel: CGFloat = 0
    public internal(set) var elapsedMs: Int64 = 0
    public internal(set) var partialTranscript: String = ""
    public internal(set) var lastError: String? = nil
    public internal(set) var isVoiceEnabledForHost: Bool = false
    public internal(set) var preferredLanguage: String? = nil
    public internal(set) var preferredVoiceId: String? = nil

    @ObservationIgnored
    public internal(set) var capturedRecordingScope: RecordingScope? = nil
    @ObservationIgnored
    var lastTranscribedScope: RecordingScope? = nil
    @ObservationIgnored
    private var recordingStartedUptime: TimeInterval = 0
    @ObservationIgnored
    var recordingSessionId: UInt64 = 0
    @ObservationIgnored
    var transcriptionSessionId: UInt64 = 0
    @ObservationIgnored
    private(set) var playbackGeneration: UInt64 = 0
    @ObservationIgnored
    let captureBuffer = OrbitMacVoiceAudioCaptureBuffer()
    @ObservationIgnored
    let resources = OrbitMacVoiceResourcesBox()

    public init() {
        resources.configurePlayback { [weak self] finishedGeneration in
            guard let self, self.playbackGeneration == finishedGeneration else { return }
            self.isSpeaking = false
        }
    }

    deinit {
        resources.teardownAll()
    }

    // MARK: - Host Voice Config Hydration

    public func refreshHostVoiceConfig(store: OrbitMacAppStore) async {
        guard let desktop = store.session?.desktop,
              let hostId = store.activeComposerHostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
            isVoiceEnabledForHost = false
            return
        }
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getVoiceConfigJson(hostId: hostId)
            }
            let currentHost = store.activeComposerHostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
            guard currentHost == hostId, let data = json.data(using: .utf8) else { return }
            let decoded = try JSONDecoder().decode(OrbitMacVoiceConfigSnapshot.self, from: data)
            isVoiceEnabledForHost = decoded.config.enabled
            preferredLanguage = decoded.config.language
            preferredVoiceId = decoded.config.voiceId
        } catch {
            // Host may be offline or on an older daemon without voice RPCs; keep native macOS
            // on-device dictation usable without noisy boot toasts.
            let currentHost = store.activeComposerHostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
            if currentHost == hostId {
                isVoiceEnabledForHost = false
            }
        }
    }

    // MARK: - Recording & Live On-Device Speech Recognition

    @discardableResult
    public func startRecording(
        store: OrbitMacAppStore? = nil,
        scope: RecordingScope? = nil,
        language: String? = nil,
        onError: ((String) -> Void)? = nil
    ) async -> Bool {
        if isRecording {
            return true
        }
        // Synchronously guard `!isStartingRecording && !isTranscribing` BEFORE the first `await` so
        // rapid clicks or overlapping transcription sessions can never install a duplicate mic tap
        // or race with an active STT decode.
        guard !isStartingRecording, !isTranscribing else {
            return false
        }
        let boundScope = scope ?? store.map(Self.currentScope(for:))
        isStartingRecording = true
        recordingSessionId &+= 1
        let sessionId = recordingSessionId
        capturedRecordingScope = boundScope
        lastTranscribedScope = nil

        stopSpeaking()
        lastError = nil

        func abortStartAttempt(message: String? = nil) -> Bool {
            if self.recordingSessionId == sessionId {
                self.isStartingRecording = false
                self.capturedRecordingScope = nil
            }
            if let message {
                self.reportError(message, onError: onError)
            }
            return false
        }

        // Guard Info.plist TCC usage descriptions before invoking AVCaptureDevice/AVAudioEngine so
        // an incomplete bundle never triggers a macOS TCC SIGABRT crash.
        guard Self.hasInfoPlistString("NSMicrophoneUsageDescription") else {
            return abortStartAttempt(
                message: OrbitL10n.tr(
                    "Microphone access requires NSMicrophoneUsageDescription in Orbit's Info.plist."
                )
            )
        }

        let micGranted = await requestMicrophonePermission()
        guard isStartingRecording, recordingSessionId == sessionId else {
            return false
        }
        if let store, let boundScope, !matchesActiveScope(boundScope, in: store) {
            return abortStartAttempt()
        }
        guard micGranted else {
            return abortStartAttempt(
                message: OrbitL10n.tr(
                    "Microphone permission denied. Enable Microphone access for Orbit in System Settings → Privacy & Security."
                )
            )
        }

        var speechAuthorized = false
        if Self.hasInfoPlistString("NSSpeechRecognitionUsageDescription") {
            speechAuthorized = await requestSpeechPermission()
            guard isStartingRecording, recordingSessionId == sessionId else {
                return false
            }
            if let store, let boundScope, !matchesActiveScope(boundScope, in: store) {
                return abortStartAttempt()
            }
            if !speechAuthorized && !isVoiceEnabledForHost {
                return abortStartAttempt(
                    message: OrbitL10n.tr(
                        "Speech Recognition permission denied. Enable Speech Recognition in System Settings → Privacy & Security or enable Host Whisper STT."
                    )
                )
            }
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            return abortStartAttempt(
                message: OrbitL10n.tr("No active microphone input device detected.")
            )
        }

        // Pre-reserve PCM & multi-channel scratch buffers off the CoreAudio real-time thread.
        captureBuffer.reset(preallocate: true)
        partialTranscript = ""
        elapsedMs = 0
        audioLevel = 0

        var activeRecognitionRequest: SFSpeechAudioBufferRecognitionRequest? = nil
        if speechAuthorized {
            let resolvedLocale = Self.resolveSpeechLocale(language: language ?? preferredLanguage)
            let recognizer = SFSpeechRecognizer(locale: resolvedLocale) ?? SFSpeechRecognizer()
            if let recognizer, recognizer.isAvailable {
                let request = SFSpeechAudioBufferRecognitionRequest()
                request.shouldReportPartialResults = true
                request.addsPunctuation = true
                if recognizer.supportsOnDeviceRecognition {
                    request.requiresOnDeviceRecognition = true
                }
                activeRecognitionRequest = request
                let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                    let transcript = result?.bestTranscription.formattedString
                    let errorMessage = error?.localizedDescription
                    Task { @MainActor [weak self] in
                        guard let self, self.recordingSessionId == sessionId else { return }
                        if let transcript, !transcript.isEmpty {
                            self.partialTranscript = transcript
                        }
                        if let errorMessage, !errorMessage.isEmpty, self.isRecording {
                            // Keep capturing audio for host Whisper even if Apple Speech drops out.
                            self.lastError = errorMessage
                        }
                    }
                }
                resources.setRecognitionPipeline(recognizer: recognizer, request: request, task: task)
            }
        }

        let bufferSink = captureBuffer
        let requestForTap = activeRecognitionRequest
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] pcmBuffer, _ in
            requestForTap?.append(pcmBuffer)
            if let level = bufferSink.ingest(buffer: pcmBuffer) {
                Task { @MainActor [weak self] in
                    guard let self, self.recordingSessionId == sessionId, self.isRecording else { return }
                    self.audioLevel = level
                }
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            resources.teardownCapture()
            captureBuffer.reset(preallocate: false)
            return abortStartAttempt(
                message: OrbitL10n.fmt("Unable to start audio capture: %@", error.localizedDescription)
            )
        }

        // Observe route / hardware configuration changes (AirPods disconnect, USB mic unplug, sample-rate switch)
        // on the active `AVAudioEngine` and cleanly stop/tear down capture instead of stalling.
        resources.setAudioEngine(engine) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.recordingSessionId == sessionId, self.isRecording else { return }
                self.handleAudioRouteConfigurationChange(onError: onError)
            }
        }
        self.recordingStartedUptime = ProcessInfo.processInfo.systemUptime
        self.isStartingRecording = false
        self.isRecording = true
        startElapsedTimer(for: sessionId)
        return true
    }

    private func handleAudioRouteConfigurationChange(onError: ((String) -> Void)?) {
        teardownCapturePipeline()
        lastTranscribedScope = nil
        captureBuffer.reset(preallocate: false)
        reportError(
            OrbitL10n.tr("Audio input device changed. Voice recording stopped."),
            onError: onError
        )
    }

    /// Cleanly tears down the audio tap, `AVAudioEngine`, timer, and `SFSpeechRecognizer` task
    /// with zero leaks, returning captured 16kHz mono PCM16LE buffer (with lazy zero-copy WAV view)
    /// and live transcript.
    @discardableResult
    public func stopRecording() -> OrbitMacVoiceCapturedAudio {
        let finalLocalTranscript = partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedDurationMs: Int64 = recordingStartedUptime > 0
            ? max(0, Int64((ProcessInfo.processInfo.systemUptime - recordingStartedUptime) * 1000))
            : elapsedMs
        let preservedScope = capturedRecordingScope

        teardownCapturePipeline()
        lastTranscribedScope = preservedScope

        let pcmData = captureBuffer.drainPcm16LeData()
        let audioDurationMs = Int64((Double(pcmData.count / 2) / Double(Self.targetSampleRateHz)) * 1000)

        return OrbitMacVoiceCapturedAudio(
            pcm16LeData: pcmData,
            sampleRateHz: Self.targetSampleRateHz,
            durationMs: max(capturedDurationMs, audioDurationMs),
            localTranscript: finalLocalTranscript
        )
    }

    public func cancelRecording() {
        teardownCapturePipeline()
        transcriptionSessionId &+= 1
        isTranscribing = false
        lastTranscribedScope = nil
        captureBuffer.reset(preallocate: false)
        lastError = nil
    }

    // MARK: - TTS Read-Aloud (`AVSpeechSynthesizer` + Optional Host WAV `AVAudioPlayer`)

    public func speak(_ text: String, language: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stopSpeaking()
        playbackGeneration &+= 1
        let gen = playbackGeneration
        startNativeSpeech(trimmed, language: language, generation: gen)
    }

    public func speakWithHostFallback(
        _ text: String,
        store: OrbitMacAppStore,
        language: String? = nil,
        voiceId: String? = nil
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stopSpeaking()
        playbackGeneration &+= 1
        let gen = playbackGeneration

        let effectiveLanguage = language ?? preferredLanguage
        let effectiveVoiceId = voiceId ?? preferredVoiceId
        let boundedText = String(trimmed.prefix(2_500))

        if isVoiceEnabledForHost,
           let desktop = store.session?.desktop,
           let hostId = store.activeScope?.hostId
               ?? store.activeComposerHostId
               ?? store.fleet.selectedHostId
               ?? store.fleet.hosts.first?.hostId {
            do {
                let wavBytes: Data? = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    let rawJson = try desktop.synthesizeVoiceSpeechJson(
                        hostId: hostId,
                        text: boundedText,
                        language: effectiveLanguage,
                        voiceId: effectiveVoiceId
                    )
                    let loweredRaw = rawJson.lowercased()
                    if loweredRaw.contains("voice_tts_disabled")
                        || loweredRaw.contains("voice_client_tts_required") {
                        return nil
                    }
                    guard let data = rawJson.data(using: .utf8) else { return nil }
                    let speech = try JSONDecoder().decode(OrbitMacVoiceSpeechResult.self, from: data)
                    if let backend = speech.backendUsed?.lowercased(),
                       (backend.contains("voice_tts_disabled") || backend.contains("voice_client_tts_required")) {
                        return nil
                    }
                    guard !speech.audioWavBase64.isEmpty else { return nil }
                    return Data(base64Encoded: speech.audioWavBase64)
                }
                guard self.playbackGeneration == gen, !Task.isCancelled else { return }
                if let wavBytes, !wavBytes.isEmpty {
                    let player = try AVAudioPlayer(data: wavBytes)
                    self.isSpeaking = true
                    if resources.startAudioPlayer(player, generation: gen) {
                        return
                    }
                    if self.playbackGeneration == gen {
                        self.isSpeaking = false
                    }
                }
            } catch {
                guard self.playbackGeneration == gen, !Task.isCancelled else { return }
                // Including `voice_tts_disabled` and `voice_client_tts_required`: fall through directly
                // to native macOS `AVSpeechSynthesizer` within the same playback generation.
            }
        }

        guard self.playbackGeneration == gen, !Task.isCancelled else { return }
        startNativeSpeech(trimmed, language: effectiveLanguage, generation: gen)
    }

    public func stopSpeaking() {
        playbackGeneration &+= 1
        resources.stopPlayback(generation: playbackGeneration)
        isSpeaking = false
    }

    private func startNativeSpeech(_ trimmedText: String, language: String?, generation: UInt64) {
        let bounded = String(trimmedText.prefix(2_500))
        let utterance = AVSpeechUtterance(string: bounded)
        let localeId = Self.resolveSpeechLocale(language: language ?? preferredLanguage).identifier
        utterance.voice = AVSpeechSynthesisVoice(language: localeId)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        isSpeaking = true
        resources.speakUtterance(utterance, generation: generation)
    }

    // MARK: - Formatting & Static Helpers

    public static func formatDuration(ms: Int64) -> String {
        let totalSeconds = max(0, Int(ms / 1000))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// Encodes raw 16kHz mono signed 16-bit little-endian PCM bytes into a standard 44-byte RIFF/WAVE container.
    nonisolated public static func encodeWav16kMono(pcm16LeData: Data, sampleRate: UInt32 = targetSampleRateHz) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let subchunk2Size = UInt32(clamping: pcm16LeData.count)
        let chunkSize = UInt32(36) &+ subchunk2Size

        var wav = Data(capacity: 44 + pcm16LeData.count)
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendUInt32LE(chunkSize, to: &wav)
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendUInt32LE(16, to: &wav) // PCM header size
        appendUInt16LE(1, to: &wav) // AudioFormat = PCM
        appendUInt16LE(numChannels, to: &wav)
        appendUInt32LE(sampleRate, to: &wav)
        appendUInt32LE(byteRate, to: &wav)
        appendUInt16LE(blockAlign, to: &wav)
        appendUInt16LE(bitsPerSample, to: &wav)
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendUInt32LE(subchunk2Size, to: &wav)
        wav.append(pcm16LeData)
        return wav
    }

    // MARK: - Internal Helpers

    func matchesActiveScope(_ expected: RecordingScope, in store: OrbitMacAppStore) -> Bool {
        let live = Self.currentScope(for: store)
        return live.draftKey == expected.draftKey
            && live.hostId == expected.hostId
            && live.agentId == expected.agentId
    }

    private func teardownCapturePipeline() {
        recordingSessionId &+= 1
        resources.teardownCapture()

        capturedRecordingScope = nil
        recordingStartedUptime = 0
        isStartingRecording = false
        isRecording = false
        audioLevel = 0
        elapsedMs = 0
        partialTranscript = ""
    }

    private func startElapsedTimer(for sessionId: UInt64) {
        let timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    return
                }
                guard let self, self.recordingSessionId == sessionId, self.isRecording else { return }
                let delta = ProcessInfo.processInfo.systemUptime - self.recordingStartedUptime
                let nextMs = max(0, Int64(delta * 1000))
                let nextWholeSecond = nextMs / 1_000
                if nextWholeSecond != (self.elapsedMs / 1_000) {
                    self.elapsedMs = nextWholeSecond * 1_000
                }
            }
        }
        resources.replaceElapsedTimerTask(timerTask)
    }

    private func reportError(_ message: String, onError: ((String) -> Void)?) {
        lastError = message
        onError?(message)
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func requestSpeechPermission() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { nextStatus in
                    continuation.resume(returning: nextStatus)
                }
            }
            return status == .authorized
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private static func hasInfoPlistString(_ key: String) -> Bool {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            return false
        }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func resolveSpeechLocale(language: String?) -> Locale {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return OrbitL10n.effectiveLocale
        }
        let lowered = raw.lowercased()
        if lowered == "zh" || lowered == "zh-cn" || lowered == "zh-hans" {
            return Locale(identifier: "zh-CN")
        }
        if lowered == "ja" || lowered == "jp" {
            return Locale(identifier: "ja-JP")
        }
        if lowered == "en" {
            return Locale(identifier: "en-US")
        }
        return Locale(identifier: raw)
    }

    nonisolated private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0x00FF))
        data.append(UInt8((value >> 8) & 0x00FF))
    }

    nonisolated private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0x0000_00FF))
        data.append(UInt8((value >> 8) & 0x0000_00FF))
        data.append(UInt8((value >> 16) & 0x0000_00FF))
        data.append(UInt8((value >> 24) & 0x0000_00FF))
    }
}
