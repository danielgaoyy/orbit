import AppKit
import AVFoundation
import Foundation
import Observation
import os
import Speech

// MARK: - Host Voice RPC Wire Models (`crates/orbit-protocol/src/voice.rs`)

public struct OrbitMacVoiceConfigSnapshot: Decodable, Equatable, Sendable {
    public struct Config: Decodable, Equatable, Sendable {
        public let enabled: Bool
        public let sttBackend: String?
        public let ttsBackend: String?
        public let language: String?
        public let voiceId: String?

        private enum CodingKeys: String, CodingKey {
            case enabled
            case sttBackend = "stt_backend"
            case ttsBackend = "tts_backend"
            case language
            case voiceId = "voice_id"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            self.sttBackend = try container.decodeIfPresent(String.self, forKey: .sttBackend)
            self.ttsBackend = try container.decodeIfPresent(String.self, forKey: .ttsBackend)
            self.language = try container.decodeIfPresent(String.self, forKey: .language)
            self.voiceId = try container.decodeIfPresent(String.self, forKey: .voiceId)
        }
    }

    public let config: Config
}

public enum OrbitMacVoiceIntent: Decodable, Equatable, Sendable {
    case sendPrompt(text: String)
    case switchAgent(query: String)
    case readLastReply
    case queueStatus
    case approvePermission(requestId: String, confirmed: Bool)
    case denyPermission(requestId: String)
    case cancel

    private enum CodingKeys: String, CodingKey {
        case kind
        case text
        case query
        case requestId = "request_id"
        case confirmed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "send_prompt":
            self = .sendPrompt(text: try container.decodeIfPresent(String.self, forKey: .text) ?? "")
        case "switch_agent":
            self = .switchAgent(query: try container.decodeIfPresent(String.self, forKey: .query) ?? "")
        case "read_last_reply":
            self = .readLastReply
        case "queue_status":
            self = .queueStatus
        case "approve_permission":
            self = .approvePermission(
                requestId: try container.decodeIfPresent(String.self, forKey: .requestId) ?? "",
                confirmed: try container.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
            )
        case "deny_permission":
            self = .denyPermission(
                requestId: try container.decodeIfPresent(String.self, forKey: .requestId) ?? ""
            )
        case "cancel":
            self = .cancel
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown voice intent kind: \(kind)"
            )
        }
    }
}

public struct OrbitMacVoiceTranscriptionResult: Decodable, Equatable, Sendable {
    public let text: String
    public let language: String?
    public let durationMs: UInt64
    public let backendUsed: String?
    public let parsedIntent: OrbitMacVoiceIntent?
    public let approvalSafety: String?

    private enum CodingKeys: String, CodingKey {
        case text
        case language
        case durationMs = "duration_ms"
        case backendUsed = "backend_used"
        case parsedIntent = "parsed_intent"
        case approvalSafety = "approval_safety"
    }

    public init(
        text: String,
        language: String? = nil,
        durationMs: UInt64 = 0,
        backendUsed: String? = nil,
        parsedIntent: OrbitMacVoiceIntent? = nil,
        approvalSafety: String? = nil
    ) {
        self.text = text
        self.language = language
        self.durationMs = durationMs
        self.backendUsed = backendUsed
        self.parsedIntent = parsedIntent
        self.approvalSafety = approvalSafety
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.language = try container.decodeIfPresent(String.self, forKey: .language)
        self.durationMs = try container.decodeIfPresent(UInt64.self, forKey: .durationMs) ?? 0
        self.backendUsed = try container.decodeIfPresent(String.self, forKey: .backendUsed)
        self.parsedIntent = try container.decodeIfPresent(OrbitMacVoiceIntent.self, forKey: .parsedIntent)
        self.approvalSafety = try container.decodeIfPresent(String.self, forKey: .approvalSafety)
    }
}

public struct OrbitMacVoiceSpeechResult: Decodable, Equatable, Sendable {
    public let audioWavBase64: String
    public let mimeType: String
    public let durationMs: UInt64
    public let backendUsed: String?

    private enum CodingKeys: String, CodingKey {
        case audioWavBase64 = "audio_wav_base64"
        case mimeType = "mime_type"
        case durationMs = "duration_ms"
        case backendUsed = "backend_used"
    }
}

public struct OrbitMacVoiceCapturedAudio: Equatable, Sendable {
    public let pcm16LeData: Data
    public let wavData: Data
    public let sampleRateHz: UInt32
    public let durationMs: Int64
    public let localTranscript: String

    public init(
        pcm16LeData: Data,
        wavData: Data,
        sampleRateHz: UInt32,
        durationMs: Int64,
        localTranscript: String
    ) {
        self.pcm16LeData = pcm16LeData
        self.wavData = wavData
        self.sampleRateHz = sampleRateHz
        self.durationMs = durationMs
        self.localTranscript = localTranscript
    }
}

// MARK: - Lock-Protected Real-Time Audio Capture Buffer (16kHz Mono PCM16LE + RMS Meter)

private final class OrbitMacVoiceAudioCaptureBuffer: @unchecked Sendable {
    static let targetSampleRate: Double = 16_000
    /// Cap buffered recording at 180 seconds (~5.76 MB) to bound peak RAM cleanly.
    private static let maxPcmBytes: Int = 16_000 * 180 * 2

    private struct Storage {
        var pcm16LeBytes: [UInt8] = []
        var phaseRemainder: Double = 0
        var lastLevelDispatchUptime: TimeInterval = 0
        var smoothedLevel: Double = 0
    }

    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    func reset() {
        lock.withLock { state in
            state.pcm16LeBytes.removeAll(keepingCapacity: false)
            state.phaseRemainder = 0
            state.lastLevelDispatchUptime = 0
            state.smoothedLevel = 0
        }
    }

    /// Processes a CoreAudio render-thread buffer: computes perceptual RMS audio level (`0...1`)
    /// and resamples to 16kHz mono PCM16LE. Returns a throttled level update (~30Hz) when due.
    func ingest(buffer: AVAudioPCMBuffer) -> CGFloat? {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let inputRate = buffer.format.sampleRate
        guard frameCount > 0, channelCount > 0, inputRate > 0,
              let channelData = buffer.floatChannelData else {
            return nil
        }

        // Compute mono downmix and RMS outside the lock to keep CoreAudio latency minimal.
        var mono = [Float](repeating: 0, count: frameCount)
        var sumSquares: Double = 0
        if channelCount == 1 {
            let ch0 = channelData[0]
            for i in 0..<frameCount {
                let sample = ch0[i]
                mono[i] = sample
                sumSquares += Double(sample * sample)
            }
        } else {
            let invChannels = 1.0 / Float(channelCount)
            for i in 0..<frameCount {
                var acc: Float = 0
                for ch in 0..<channelCount {
                    acc += channelData[ch][i]
                }
                let sample = acc * invChannels
                mono[i] = sample
                sumSquares += Double(sample * sample)
            }
        }

        let rms = sqrt(sumSquares / Double(frameCount))
        let instantLevel = min(1.0, max(0.0, pow(min(1.0, rms * 7.5), 0.65)))
        let step = inputRate / Self.targetSampleRate
        let now = ProcessInfo.processInfo.systemUptime

        return lock.withLock { state in
            // Linearly resample mono float samples into 16kHz Int16LE bytes.
            if state.pcm16LeBytes.count < Self.maxPcmBytes {
                var pos = state.phaseRemainder
                let limit = Double(frameCount)
                while pos < limit && state.pcm16LeBytes.count + 2 <= Self.maxPcmBytes {
                    let idx0 = Int(pos)
                    let frac = Float(pos - Double(idx0))
                    let s0 = mono[idx0]
                    let s1 = (idx0 + 1 < frameCount) ? mono[idx0 + 1] : s0
                    let interpolated = s0 + (s1 - s0) * frac
                    let clamped = max(-1.0, min(1.0, interpolated))
                    let scaled = Int16(clamping: Int((clamped * 32767.0).rounded()))
                    let raw = UInt16(bitPattern: scaled)
                    state.pcm16LeBytes.append(UInt8(raw & 0x00FF))
                    state.pcm16LeBytes.append(UInt8((raw >> 8) & 0x00FF))
                    pos += step
                }
                state.phaseRemainder = max(0, pos - limit)
            }

            // Smooth attack/release for calm native waveform bars, throttled to ~30Hz.
            let alpha = instantLevel > state.smoothedLevel ? 0.55 : 0.25
            state.smoothedLevel = state.smoothedLevel + (instantLevel - state.smoothedLevel) * alpha
            guard now - state.lastLevelDispatchUptime >= 0.033 else {
                return nil
            }
            state.lastLevelDispatchUptime = now
            return CGFloat(state.smoothedLevel)
        }
    }

    func drainPcm16LeData() -> Data {
        lock.withLock { state in
            let data = Data(state.pcm16LeBytes)
            state.pcm16LeBytes.removeAll(keepingCapacity: false)
            state.phaseRemainder = 0
            state.smoothedLevel = 0
            return data
        }
    }
}

// MARK: - Playback Delegate Proxy (`AVSpeechSynthesizerDelegate` + `AVAudioPlayerDelegate`)

private final class OrbitMacVoicePlaybackDelegate: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate, @unchecked Sendable {
    private let onFinishedLock = OSAllocatedUnfairLock<(@MainActor () -> Void)?>(initialState: nil)

    func setOnFinished(_ callback: (@MainActor () -> Void)?) {
        onFinishedLock.withLock { $0 = callback }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        notifyFinished()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        notifyFinished()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        notifyFinished()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        notifyFinished()
    }

    private func notifyFinished() {
        let callback = onFinishedLock.withLock { $0 }
        guard let callback else { return }
        Task { @MainActor in
            callback()
        }
    }
}

// MARK: - Thread-Safe Resource Box (macOS 14.0-Compatible Zero-Unsafe `deinit` Teardown)

private final class OrbitMacVoiceResourcesBox: @unchecked Sendable {
    private struct Storage {
        var audioEngine: AVAudioEngine?
        var speechRecognizer: SFSpeechRecognizer?
        var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
        var recognitionTask: SFSpeechRecognitionTask?
        var elapsedTimerTask: Task<Void, Never>?
        var audioPlayer: AVAudioPlayer?
        let speechSynthesizer = AVSpeechSynthesizer()
        let playbackDelegate = OrbitMacVoicePlaybackDelegate()
    }

    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    func configurePlayback(onFinished: @escaping @MainActor () -> Void) {
        lock.withLock { state in
            state.playbackDelegate.setOnFinished(onFinished)
            state.speechSynthesizer.delegate = state.playbackDelegate
        }
    }

    func setRecognitionPipeline(
        recognizer: SFSpeechRecognizer?,
        request: SFSpeechAudioBufferRecognitionRequest?,
        task: SFSpeechRecognitionTask?
    ) {
        lock.withLock { state in
            state.speechRecognizer = recognizer
            state.recognitionRequest = request
            state.recognitionTask = task
        }
    }

    func setAudioEngine(_ engine: AVAudioEngine?) {
        lock.withLock { state in
            state.audioEngine = engine
        }
    }

    func replaceElapsedTimerTask(_ task: Task<Void, Never>?) {
        let previous: Task<Void, Never>? = lock.withLock { state in
            let old = state.elapsedTimerTask
            state.elapsedTimerTask = task
            return old
        }
        previous?.cancel()
    }

    func clearAudioPlayerAndCheckSpeaking() -> Bool {
        lock.withLock { state in
            state.audioPlayer = nil
            return state.speechSynthesizer.isSpeaking
        }
    }

    func speakUtterance(_ utterance: AVSpeechUtterance) {
        let synth = lock.withLock { state in
            state.speechSynthesizer
        }
        synth.speak(utterance)
    }

    func startAudioPlayer(_ player: AVAudioPlayer) -> Bool {
        let delegate = lock.withLock { state in
            state.playbackDelegate
        }
        player.delegate = delegate
        player.prepareToPlay()
        lock.withLock { state in
            state.audioPlayer = player
        }
        if player.play() {
            return true
        }
        lock.withLock { state in
            if state.audioPlayer === player {
                state.audioPlayer = nil
            }
        }
        player.delegate = nil
        return false
    }

    func teardownCapture() {
        let extracted: (
            timer: Task<Void, Never>?,
            engine: AVAudioEngine?,
            request: SFSpeechAudioBufferRecognitionRequest?,
            task: SFSpeechRecognitionTask?
        ) = lock.withLock { state in
            let tuple = (
                state.elapsedTimerTask,
                state.audioEngine,
                state.recognitionRequest,
                state.recognitionTask
            )
            state.elapsedTimerTask = nil
            state.audioEngine = nil
            state.recognitionRequest = nil
            state.recognitionTask = nil
            state.speechRecognizer = nil
            return tuple
        }

        extracted.timer?.cancel()
        if let engine = extracted.engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        extracted.request?.endAudio()
        extracted.task?.cancel()
    }

    func stopPlayback() {
        let extracted: (player: AVAudioPlayer?, synth: AVSpeechSynthesizer) = lock.withLock { state in
            let player = state.audioPlayer
            state.audioPlayer = nil
            return (player, state.speechSynthesizer)
        }
        if let player = extracted.player {
            player.stop()
            player.delegate = nil
        }
        if extracted.synth.isSpeaking {
            extracted.synth.stopSpeaking(at: .immediate)
        }
    }

    /// Thread-safe full teardown invoked from `OrbitMacVoiceDictationController.deinit`
    /// without `isolated deinit` or `unsafe` pointers.
    func teardownAll() {
        let extracted: (
            timer: Task<Void, Never>?,
            engine: AVAudioEngine?,
            request: SFSpeechAudioBufferRecognitionRequest?,
            task: SFSpeechRecognitionTask?,
            player: AVAudioPlayer?,
            synth: AVSpeechSynthesizer
        ) = lock.withLock { state in
            let tuple = (
                state.elapsedTimerTask,
                state.audioEngine,
                state.recognitionRequest,
                state.recognitionTask,
                state.audioPlayer,
                state.speechSynthesizer
            )
            state.elapsedTimerTask = nil
            state.audioEngine = nil
            state.recognitionRequest = nil
            state.recognitionTask = nil
            state.speechRecognizer = nil
            state.audioPlayer = nil
            state.playbackDelegate.setOnFinished(nil)
            return tuple
        }

        extracted.timer?.cancel()
        if let engine = extracted.engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        extracted.request?.endAudio()
        extracted.task?.cancel()
        if let player = extracted.player {
            player.stop()
            player.delegate = nil
        }
        extracted.synth.delegate = nil
        extracted.synth.stopSpeaking(at: .immediate)
    }
}

// MARK: - Native macOS Voice Dictation & Speech Playback Controller

@MainActor
@Observable
public final class OrbitMacVoiceDictationController {
    public static let targetSampleRateHz: UInt32 = 16_000

    public private(set) var isRecording: Bool = false
    public private(set) var isTranscribing: Bool = false
    public private(set) var isSpeaking: Bool = false
    /// Live RMS audio level (`0...1`) driving the subtle waveform bars inside the Composer.
    public private(set) var audioLevel: CGFloat = 0
    public private(set) var elapsedMs: Int64 = 0
    public private(set) var partialTranscript: String = ""
    public private(set) var lastError: String? = nil
    public private(set) var isVoiceEnabledForHost: Bool = false
    public private(set) var preferredLanguage: String? = nil
    public private(set) var preferredVoiceId: String? = nil

    @ObservationIgnored
    private var recordingStartedUptime: TimeInterval = 0
    @ObservationIgnored
    private var recordingSessionId: UInt64 = 0
    @ObservationIgnored
    private let captureBuffer = OrbitMacVoiceAudioCaptureBuffer()
    @ObservationIgnored
    private let resources = OrbitMacVoiceResourcesBox()

    public init() {
        resources.configurePlayback { [weak self] in
            guard let self else { return }
            let stillSpeaking = self.resources.clearAudioPlayerAndCheckSpeaking()
            if !stillSpeaking {
                self.isSpeaking = false
            }
        }
    }

    deinit {
        resources.teardownAll()
    }

    // MARK: - Host Voice Config Hydration

    public func refreshHostVoiceConfig(store: OrbitMacAppStore) async {
        guard let desktop = store.session?.desktop,
              let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
            isVoiceEnabledForHost = false
            return
        }
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getVoiceConfigJson(hostId: hostId)
            }
            guard let data = json.data(using: .utf8) else { return }
            let decoded = try JSONDecoder().decode(OrbitMacVoiceConfigSnapshot.self, from: data)
            isVoiceEnabledForHost = decoded.config.enabled
            preferredLanguage = decoded.config.language
            preferredVoiceId = decoded.config.voiceId
        } catch {
            // Host may be offline or on an older daemon without voice RPCs; keep native macOS
            // on-device dictation usable without noisy boot toasts.
            isVoiceEnabledForHost = false
        }
    }

    // MARK: - Recording & Live On-Device Speech Recognition

    @discardableResult
    public func startRecording(
        language: String? = nil,
        onError: ((String) -> Void)? = nil
    ) async -> Bool {
        if isRecording {
            return true
        }
        stopSpeaking()
        lastError = nil

        // Guard Info.plist TCC usage descriptions before invoking AVCaptureDevice/AVAudioEngine so
        // an incomplete bundle never triggers a macOS TCC SIGABRT crash.
        guard Self.hasInfoPlistString("NSMicrophoneUsageDescription") else {
            let msg = OrbitL10n.tr(
                "Microphone access requires NSMicrophoneUsageDescription in Orbit's Info.plist."
            )
            reportError(msg, onError: onError)
            return false
        }

        let micGranted = await requestMicrophonePermission()
        guard micGranted else {
            let msg = OrbitL10n.tr(
                "Microphone permission denied. Enable Microphone access for Orbit in System Settings → Privacy & Security."
            )
            reportError(msg, onError: onError)
            return false
        }

        var speechAuthorized = false
        if Self.hasInfoPlistString("NSSpeechRecognitionUsageDescription") {
            speechAuthorized = await requestSpeechPermission()
            if !speechAuthorized && !isVoiceEnabledForHost {
                let msg = OrbitL10n.tr(
                    "Speech Recognition permission denied. Enable Speech Recognition in System Settings → Privacy & Security or enable Host Whisper STT."
                )
                reportError(msg, onError: onError)
                return false
            }
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            let msg = OrbitL10n.tr("No active microphone input device detected.")
            reportError(msg, onError: onError)
            return false
        }

        recordingSessionId &+= 1
        let sessionId = recordingSessionId
        captureBuffer.reset()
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
            let msg = OrbitL10n.fmt("Unable to start audio capture: %@", error.localizedDescription)
            reportError(msg, onError: onError)
            return false
        }

        resources.setAudioEngine(engine)
        self.recordingStartedUptime = ProcessInfo.processInfo.systemUptime
        self.isRecording = true
        startElapsedTimer(for: sessionId)
        return true
    }

    /// Cleanly tears down the audio tap, `AVAudioEngine`, timer, and `SFSpeechRecognizer` task
    /// with zero leaks, returning captured 16kHz mono PCM16LE + WAV buffers and live transcript.
    @discardableResult
    public func stopRecording() -> OrbitMacVoiceCapturedAudio {
        let finalLocalTranscript = partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedDurationMs: Int64 = recordingStartedUptime > 0
            ? max(0, Int64((ProcessInfo.processInfo.systemUptime - recordingStartedUptime) * 1000))
            : elapsedMs

        teardownCapturePipeline()

        let pcmData = captureBuffer.drainPcm16LeData()
        let wavData = Self.encodeWav16kMono(pcm16LeData: pcmData, sampleRate: Self.targetSampleRateHz)
        let audioDurationMs = Int64((Double(pcmData.count / 2) / Double(Self.targetSampleRateHz)) * 1000)

        return OrbitMacVoiceCapturedAudio(
            pcm16LeData: pcmData,
            wavData: wavData,
            sampleRateHz: Self.targetSampleRateHz,
            durationMs: max(capturedDurationMs, audioDurationMs),
            localTranscript: finalLocalTranscript
        )
    }

    public func cancelRecording() {
        teardownCapturePipeline()
        captureBuffer.reset()
        lastError = nil
    }

    // MARK: - Dual Transcription Pipeline (Live SFSpeechRecognizer + Host Whisper RPC)

    public func stopAndTranscribe(
        store: OrbitMacAppStore,
        language: String? = nil
    ) async -> OrbitMacVoiceTranscriptionResult? {
        let captured = stopRecording()
        let effectiveLanguage = language ?? preferredLanguage
        let hasAudio = !captured.pcm16LeData.isEmpty
        let hasLocalTranscript = !captured.localTranscript.isEmpty

        guard hasAudio || hasLocalTranscript else {
            let msg = OrbitL10n.tr("No speech detected")
            lastError = msg
            store.showToast(msg, style: .info)
            return nil
        }

        isTranscribing = true
        defer { isTranscribing = false }

        let hostId = store.activeScope?.hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
        let agentId = store.activeScope?.agentId

        // Path 1: Host Whisper / SenseVoice / OpenAI-compatible STT RPC strictly when host voice is enabled.
        if isVoiceEnabledForHost,
           let desktop = store.session?.desktop,
           let hostId,
           hasAudio {
            let pcmData = captured.pcm16LeData
            let sampleRate = captured.sampleRateHz
            do {
                let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    let pcmBase64 = pcmData.base64EncodedString()
                    return try desktop.transcribeVoiceAudioJson(
                        hostId: hostId,
                        pcm16LeBase64: pcmBase64,
                        sampleRateHz: sampleRate,
                        language: effectiveLanguage,
                        agentId: agentId
                    )
                }
                if let data = rawJson.data(using: .utf8) {
                    let result = try JSONDecoder().decode(OrbitMacVoiceTranscriptionResult.self, from: data)
                    let trimmedHostText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedHostText.isEmpty || result.parsedIntent != nil {
                        return result
                    }
                    // Host returned `system_client_fallback` with empty text -> parse local transcript on host.
                    if hasLocalTranscript {
                        return await parseTranscriptWithHostOrLocalFallback(
                            desktop: desktop,
                            hostId: hostId,
                            agentId: agentId,
                            transcript: captured.localTranscript,
                            language: effectiveLanguage,
                            durationMs: captured.durationMs
                        )
                    }
                }
            } catch {
                // If host STT failed, seamlessly degrade to on-device SFSpeechRecognizer
                // transcript when captured; otherwise surface the real host error to the user!
                if hasLocalTranscript {
                    return await parseTranscriptWithHostOrLocalFallback(
                        desktop: desktop,
                        hostId: hostId,
                        agentId: agentId,
                        transcript: captured.localTranscript,
                        language: effectiveLanguage,
                        durationMs: captured.durationMs
                    )
                }
                let msg = error.localizedDescription
                lastError = msg
                store.showToast(msg, style: .error)
                return nil
            }
        }

        // Path 2: On-device Apple SFSpeechRecognizer transcript (host STT disabled or disconnected).
        if hasLocalTranscript {
            if let desktop = store.session?.desktop, let hostId {
                return await parseTranscriptWithHostOrLocalFallback(
                    desktop: desktop,
                    hostId: hostId,
                    agentId: agentId,
                    transcript: captured.localTranscript,
                    language: effectiveLanguage,
                    durationMs: captured.durationMs
                )
            }
            return OrbitMacVoiceTranscriptionResult(
                text: captured.localTranscript,
                language: effectiveLanguage,
                durationMs: UInt64(max(0, captured.durationMs)),
                backendUsed: "apple_speech",
                parsedIntent: nil,
                approvalSafety: nil
            )
        }

        let msg = OrbitL10n.tr("No speech detected")
        lastError = msg
        store.showToast(msg, style: .info)
        return nil
    }

    /// Executes a daemon-parsed voice intent or appends transcribed text cleanly into the Composer.
    public func executeTranscriptionResult(
        _ result: OrbitMacVoiceTranscriptionResult,
        store: OrbitMacAppStore,
        onAppendText: (String) -> Void,
        onSubmitPrompt: (_ steerOverride: Bool?) -> Void
    ) async {
        let hostId = store.activeScope?.hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
        let agentId = store.activeScope?.agentId

        guard let intent = result.parsedIntent else {
            let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                store.showToast(OrbitL10n.tr("No speech detected"), style: .info)
            } else {
                onAppendText(trimmed)
            }
            return
        }

        switch intent {
        case let .sendPrompt(text):
            let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty else {
                store.showToast(OrbitL10n.tr("No speech detected"), style: .info)
                return
            }
            let currentBlank = store.composer.text.allSatisfy(\.isWhitespace)
            let explicitSend = currentBlank
                && spoken.lowercased() != result.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            onAppendText(spoken)
            if explicitSend {
                onSubmitPrompt(nil)
            }

        case let .switchAgent(query):
            if let modeAlias = Self.resolveVoiceModeAlias(query) {
                if modeAlias == .fullAccess {
                    store.showToast(
                        OrbitL10n.tr("Full Access mode must be enabled manually"),
                        style: .warning
                    )
                    return
                }
                store.selectComposerMode(modeAlias)
                store.showToast(
                    OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(modeAlias)),
                    style: .success
                )
                return
            }
            let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let hostId,
               let agents = (store.fleet.hostDetailsById[hostId] ?? store.fleet.activeHostDetail)?.agents,
               let matched = agents.first(where: {
                   $0.title.lowercased().contains(lowered)
                       || $0.providerLabel.lowercased().contains(lowered)
                       || $0.agentId.lowercased() == lowered
               }) {
                store.selectSession(hostId: hostId, agentId: matched.agentId)
                let title = matched.title.isEmpty ? matched.providerLabel : matched.title
                store.showToast(OrbitL10n.fmt("Switched to %@", title), style: .success)
            } else {
                store.showToast(OrbitL10n.fmt("Agent not found: %@", query), style: .warning)
            }

        case .readLastReply:
            guard let replyText = Self.extractLastAssistantReply(from: store.activeStageStore?.turns ?? []),
                  !replyText.isEmpty else {
                store.showToast(OrbitL10n.tr("No assistant reply to read"), style: .info)
                return
            }
            await speakWithHostFallback(
                replyText,
                store: store,
                language: result.language ?? preferredLanguage,
                voiceId: preferredVoiceId
            )

        case .queueStatus:
            let count = store.activeAgent?.queuedPrompts.count ?? 0
            if count == 0 {
                store.showToast(OrbitL10n.tr("No queued prompts"), style: .info)
            } else {
                store.showToast(OrbitL10n.fmt("%d queued prompts", count), style: .info)
            }

        case let .approvePermission(requestId, confirmed):
            let trimmedRequestId = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
            let safety = result.approvalSafety ?? "requires_visual_confirmation"
            guard !trimmedRequestId.isEmpty,
                  safety == "allowed",
                  confirmed,
                  let desktop = store.session?.desktop,
                  let hostId,
                  let agentId else {
                store.showToast(
                    OrbitL10n.tr("Visual confirmation required for pending permission request"),
                    style: .warning
                )
                return
            }
            do {
                let rawSafety = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.approveVoicePermissionJson(
                        hostId: hostId,
                        agentId: agentId,
                        permissionRequestId: trimmedRequestId,
                        confirmed: true
                    )
                }
                if Self.isVoiceApprovalAllowed(rawJson: rawSafety) {
                    if let core = store.session?.core {
                        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
                        if let stageStore = store.stagePool.existingStore(for: scope) {
                            await stageStore.refreshDelta(core: core)
                        }
                        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
                        store.syncDerivedActiveState()
                    }
                    store.showToast(OrbitL10n.tr("Permission approved by voice"), style: .success)
                } else {
                    store.showToast(
                        OrbitL10n.tr("Visual confirmation required for pending permission request"),
                        style: .warning
                    )
                }
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }

        case let .denyPermission(requestId):
            let trimmedRequestId = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRequestId.isEmpty, let agentId else { return }
            let scopedStageStore: OrbitStageStore? = {
                if let hostId {
                    return store.stagePool.existingStore(for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId))
                        ?? store.activeStageStore
                }
                return store.activeStageStore
            }()
            let pendingAllowedDecisions: [String] = {
                guard let pending = scopedStageStore?.pendingPermissions else { return [] }
                for item in pending {
                    if case let .permissionRequest(_, reqId, _, _, _, allowedDecisions, _, _, _, _, _) = item,
                       reqId == trimmedRequestId {
                        return allowedDecisions
                    }
                }
                return []
            }()
            let denyToken = OrbitMacAppStore.resolveWireDenyDecision(from: pendingAllowedDecisions) ?? "deny"
            store.resolvePermission(requestId: trimmedRequestId, decision: denyToken)
            store.showToast(OrbitL10n.tr("Permission denied by voice"), style: .info)

        case .cancel:
            if store.activeAgentBusy {
                store.stopActiveAgent()
                store.showToast(OrbitL10n.tr("Stopped active agent"), style: .info)
            } else {
                store.showToast(OrbitL10n.tr("Voice command canceled"), style: .info)
            }
        }
    }

    // MARK: - TTS Read-Aloud (`AVSpeechSynthesizer` + Optional Host WAV `AVAudioPlayer`)

    public func speak(_ text: String, language: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stopSpeaking()

        let bounded = String(trimmed.prefix(2_500))
        let utterance = AVSpeechUtterance(string: bounded)
        let localeId = Self.resolveSpeechLocale(language: language ?? preferredLanguage).identifier
        utterance.voice = AVSpeechSynthesisVoice(language: localeId)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        isSpeaking = true
        resources.speakUtterance(utterance)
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

        let effectiveLanguage = language ?? preferredLanguage
        let effectiveVoiceId = voiceId ?? preferredVoiceId
        let boundedText = String(trimmed.prefix(2_500))

        if let desktop = store.session?.desktop,
           let hostId = store.activeScope?.hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId {
            do {
                let wavBytes: Data? = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    let rawJson = try desktop.synthesizeVoiceSpeechJson(
                        hostId: hostId,
                        text: boundedText,
                        language: effectiveLanguage,
                        voiceId: effectiveVoiceId
                    )
                    guard let data = rawJson.data(using: .utf8) else { return nil }
                    let speech = try JSONDecoder().decode(OrbitMacVoiceSpeechResult.self, from: data)
                    return Data(base64Encoded: speech.audioWavBase64)
                }
                if let wavBytes, !wavBytes.isEmpty {
                    let player = try AVAudioPlayer(data: wavBytes)
                    self.isSpeaking = true
                    if resources.startAudioPlayer(player) {
                        return
                    }
                    self.isSpeaking = false
                }
            } catch {
                let desc = error.localizedDescription.lowercased()
                if desc.contains("voice_tts_disabled") {
                    store.showToast(OrbitL10n.tr("Voice TTS is disabled on this host"), style: .info)
                    return
                }
                // Fall back to native macOS AVSpeechSynthesizer cleanly.
            }
        }

        speak(trimmed, language: language)
    }

    public func stopSpeaking() {
        resources.stopPlayback()
        isSpeaking = false
    }

    // MARK: - Formatting & Static Helpers

    public static func formatDuration(ms: Int64) -> String {
        let totalSeconds = max(0, Int(ms / 1000))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// Encodes raw 16kHz mono signed 16-bit little-endian PCM bytes into a standard 44-byte RIFF/WAVE container.
    public static func encodeWav16kMono(pcm16LeData: Data, sampleRate: UInt32 = targetSampleRateHz) -> Data {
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

    // MARK: - Private Helpers

    private func teardownCapturePipeline() {
        recordingSessionId &+= 1
        resources.teardownCapture()

        recordingStartedUptime = 0
        isRecording = false
        audioLevel = 0
        elapsedMs = 0
        partialTranscript = ""
    }

    private func startElapsedTimer(for sessionId: UInt64) {
        let timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 100_000_000)
                } catch {
                    return
                }
                guard let self, self.recordingSessionId == sessionId, self.isRecording else { return }
                let delta = ProcessInfo.processInfo.systemUptime - self.recordingStartedUptime
                self.elapsedMs = max(0, Int64(delta * 1000))
            }
        }
        resources.replaceElapsedTimerTask(timerTask)
    }

    private func parseTranscriptWithHostOrLocalFallback(
        desktop: OrbitDesktopCore,
        hostId: String,
        agentId: String?,
        transcript: String,
        language: String?,
        durationMs: Int64
    ) async -> OrbitMacVoiceTranscriptionResult {
        do {
            let parsedJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.parseVoiceTranscriptJson(
                    hostId: hostId,
                    text: transcript,
                    language: language,
                    agentId: agentId
                )
            }
            if let data = parsedJson.data(using: .utf8) {
                return try JSONDecoder().decode(OrbitMacVoiceTranscriptionResult.self, from: data)
            }
        } catch {
            // Fall back cleanly to the captured local transcript if host intent parsing is unavailable.
        }
        return OrbitMacVoiceTranscriptionResult(
            text: transcript,
            language: language,
            durationMs: UInt64(max(0, durationMs)),
            backendUsed: "apple_speech",
            parsedIntent: nil,
            approvalSafety: nil
        )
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

    private static func resolveSpeechLocale(language: String?) -> Locale {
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

    private static func isVoiceApprovalAllowed(rawJson: String) -> Bool {
        guard let data = rawJson.data(using: .utf8) else { return false }
        if let decodedString = try? JSONDecoder().decode(String.self, from: data) {
            return decodedString == "allowed"
        }
        struct SafetyEnvelope: Decodable {
            let approvalSafety: String?
            let safety: String?

            private enum CodingKeys: String, CodingKey {
                case approvalSafety = "approval_safety"
                case safety
            }
        }
        if let envelope = try? JSONDecoder().decode(SafetyEnvelope.self, from: data) {
            return envelope.approvalSafety == "allowed" || envelope.safety == "allowed"
        }
        return false
    }

    private static func resolveVoiceModeAlias(_ query: String) -> FfiSessionMode? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch q {
        case "supervised", "always ask", "default", "监督", "始终询问", "確認":
            return .default
        case "auto", "自动", "自動":
            return .auto
        case "edits", "accept edits", "接受编辑", "編集を許可":
            return .acceptEdits
        case "full", "full access", "full-access", "full_access", "yolo", "bypass", "完全访问", "フルアクセス":
            return .fullAccess
        default:
            return nil
        }
    }

    private static func extractLastAssistantReply(from turns: [FfiStageTurn]) -> String? {
        for turn in turns.reversed() {
            if let terminal = turn.terminalReply,
               case let .assistantMessage(_, _, text, _, _, _) = terminal {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let last = turn.lastAssistantReply,
               case let .assistantMessage(_, _, text, _, _, _) = last {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0x00FF))
        data.append(UInt8((value >> 8) & 0x00FF))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0x0000_00FF))
        data.append(UInt8((value >> 8) & 0x0000_00FF))
        data.append(UInt8((value >> 16) & 0x0000_00FF))
        data.append(UInt8((value >> 24) & 0x0000_00FF))
    }
}
