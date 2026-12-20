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
    private let explicitWavData: Data?
    public let sampleRateHz: UInt32
    public let durationMs: Int64
    public let localTranscript: String

    public var wavData: Data {
        explicitWavData
            ?? OrbitMacVoiceDictationController.encodeWav16kMono(
                pcm16LeData: pcm16LeData,
                sampleRate: sampleRateHz
            )
    }

    public init(
        pcm16LeData: Data,
        sampleRateHz: UInt32,
        durationMs: Int64,
        localTranscript: String
    ) {
        self.pcm16LeData = pcm16LeData
        self.explicitWavData = nil
        self.sampleRateHz = sampleRateHz
        self.durationMs = durationMs
        self.localTranscript = localTranscript
    }

    public init(
        pcm16LeData: Data,
        wavData: Data,
        sampleRateHz: UInt32,
        durationMs: Int64,
        localTranscript: String
    ) {
        self.pcm16LeData = pcm16LeData
        self.explicitWavData = wavData
        self.sampleRateHz = sampleRateHz
        self.durationMs = durationMs
        self.localTranscript = localTranscript
    }

    public static func == (lhs: OrbitMacVoiceCapturedAudio, rhs: OrbitMacVoiceCapturedAudio) -> Bool {
        lhs.pcm16LeData == rhs.pcm16LeData
            && lhs.sampleRateHz == rhs.sampleRateHz
            && lhs.durationMs == rhs.durationMs
            && lhs.localTranscript == rhs.localTranscript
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
    struct Callbacks: Sendable {
        var onSynthesizerEnded: (@Sendable (AVSpeechSynthesizer, AVSpeechUtterance) -> Void)?
        var onAudioPlayerEnded: (@Sendable (AVAudioPlayer) -> Void)?
    }

    private let callbacksLock = OSAllocatedUnfairLock<Callbacks>(initialState: Callbacks())

    func setCallbacks(
        onSynthesizerEnded: (@Sendable (AVSpeechSynthesizer, AVSpeechUtterance) -> Void)?,
        onAudioPlayerEnded: (@Sendable (AVAudioPlayer) -> Void)?
    ) {
        callbacksLock.withLock { state in
            state.onSynthesizerEnded = onSynthesizerEnded
            state.onAudioPlayerEnded = onAudioPlayerEnded
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let handler = callbacksLock.withLock { $0.onSynthesizerEnded }
        handler?(synthesizer, utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let handler = callbacksLock.withLock { $0.onSynthesizerEnded }
        handler?(synthesizer, utterance)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let handler = callbacksLock.withLock { $0.onAudioPlayerEnded }
        handler?(player)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let handler = callbacksLock.withLock { $0.onAudioPlayerEnded }
        handler?(player)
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
        var activePlaybackGeneration: UInt64 = 0
        var activeUtterance: AVSpeechUtterance?
        var utteranceGeneration: UInt64 = 0
        var audioPlayer: AVAudioPlayer?
        var playerGeneration: UInt64 = 0
        let speechSynthesizer = AVSpeechSynthesizer()
        let playbackDelegate = OrbitMacVoicePlaybackDelegate()
    }

    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    func configurePlayback(onGenerationFinished: @escaping @MainActor @Sendable (UInt64) -> Void) {
        lock.withLock { state in
            state.playbackDelegate.setCallbacks(
                onSynthesizerEnded: { [weak self] synthesizer, utterance in
                    guard let self else { return }
                    let matchedGen: UInt64? = self.lock.withLock { inner in
                        guard synthesizer === inner.speechSynthesizer,
                              inner.activeUtterance === utterance,
                              inner.utteranceGeneration == inner.activePlaybackGeneration else {
                            return nil
                        }
                        inner.activeUtterance = nil
                        return inner.utteranceGeneration
                    }
                    guard let matchedGen else { return }
                    Task { @MainActor in
                        onGenerationFinished(matchedGen)
                    }
                },
                onAudioPlayerEnded: { [weak self] player in
                    guard let self else { return }
                    let matchedGen: UInt64? = self.lock.withLock { inner in
                        guard inner.audioPlayer === player,
                              inner.playerGeneration == inner.activePlaybackGeneration else {
                            return nil
                        }
                        inner.audioPlayer = nil
                        return inner.playerGeneration
                    }
                    guard let matchedGen else { return }
                    Task { @MainActor in
                        onGenerationFinished(matchedGen)
                    }
                }
            )
            state.speechSynthesizer.delegate = state.playbackDelegate
        }
    }

    func setRecognitionPipeline(
        recognizer: SFSpeechRecognizer?,
        request: SFSpeechAudioBufferRecognitionRequest?,
        task: SFSpeechRecognitionTask?
    ) {
        let previous: (request: SFSpeechAudioBufferRecognitionRequest?, task: SFSpeechRecognitionTask?) = lock.withLock { state in
            let oldReq = state.recognitionRequest
            let oldTask = state.recognitionTask
            state.speechRecognizer = recognizer
            state.recognitionRequest = request
            state.recognitionTask = task
            return (oldReq !== request ? oldReq : nil, oldTask !== task ? oldTask : nil)
        }
        previous.request?.endAudio()
        previous.task?.cancel()
    }

    func setAudioEngine(_ engine: AVAudioEngine?) {
        let previousEngine: AVAudioEngine? = lock.withLock { state in
            let old = state.audioEngine
            state.audioEngine = engine
            return (old !== engine) ? old : nil
        }
        if let previousEngine {
            previousEngine.inputNode.removeTap(onBus: 0)
            previousEngine.stop()
            previousEngine.reset()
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

    func speakUtterance(_ utterance: AVSpeechUtterance, generation: UInt64) {
        let extracted: (oldPlayer: AVAudioPlayer?, synth: AVSpeechSynthesizer) = lock.withLock { state in
            let oldPlayer = state.audioPlayer
            state.audioPlayer = nil
            state.playerGeneration = 0
            state.activePlaybackGeneration = generation
            state.activeUtterance = utterance
            state.utteranceGeneration = generation
            return (oldPlayer, state.speechSynthesizer)
        }
        if let oldPlayer = extracted.oldPlayer {
            oldPlayer.delegate = nil
            oldPlayer.stop()
        }
        extracted.synth.speak(utterance)
    }

    func startAudioPlayer(_ player: AVAudioPlayer, generation: UInt64) -> Bool {
        let delegate = lock.withLock { state in
            state.playbackDelegate
        }
        player.delegate = delegate
        player.prepareToPlay()
        let oldPlayer: AVAudioPlayer? = lock.withLock { state in
            let prev = (state.audioPlayer !== player) ? state.audioPlayer : nil
            state.activePlaybackGeneration = generation
            state.activeUtterance = nil
            state.utteranceGeneration = 0
            state.audioPlayer = player
            state.playerGeneration = generation
            return prev
        }
        if let oldPlayer {
            oldPlayer.delegate = nil
            oldPlayer.stop()
        }
        if player.play() {
            return true
        }
        lock.withLock { state in
            if state.audioPlayer === player {
                state.audioPlayer = nil
                state.playerGeneration = 0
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

    func stopPlayback(generation: UInt64) {
        let extracted: (player: AVAudioPlayer?, synth: AVSpeechSynthesizer) = lock.withLock { state in
            state.activePlaybackGeneration = generation
            state.activeUtterance = nil
            state.utteranceGeneration = 0
            let player = state.audioPlayer
            state.audioPlayer = nil
            state.playerGeneration = 0
            return (player, state.speechSynthesizer)
        }
        if let player = extracted.player {
            player.delegate = nil
            player.stop()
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
            state.activePlaybackGeneration &+= 1
            state.activeUtterance = nil
            state.utteranceGeneration = 0
            state.audioPlayer = nil
            state.playerGeneration = 0
            state.playbackDelegate.setCallbacks(onSynthesizerEnded: nil, onAudioPlayerEnded: nil)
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
            player.delegate = nil
            player.stop()
        }
        extracted.synth.delegate = nil
        extracted.synth.stopSpeaking(at: .immediate)
    }
}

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

    public private(set) var isStartingRecording: Bool = false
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
    public private(set) var capturedRecordingScope: RecordingScope? = nil
    @ObservationIgnored
    private var lastTranscribedScope: RecordingScope? = nil
    @ObservationIgnored
    private var recordingStartedUptime: TimeInterval = 0
    @ObservationIgnored
    private var recordingSessionId: UInt64 = 0
    @ObservationIgnored
    private(set) var playbackGeneration: UInt64 = 0
    @ObservationIgnored
    private let captureBuffer = OrbitMacVoiceAudioCaptureBuffer()
    @ObservationIgnored
    private let resources = OrbitMacVoiceResourcesBox()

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
        // Synchronously claim `isStartingRecording` BEFORE the first `await` so rapid double-clicks
        // can never race past TCC awaits and install a duplicate unstopped `AVAudioEngine` mic tap.
        guard !isStartingRecording else {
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
            return abortStartAttempt(
                message: OrbitL10n.fmt("Unable to start audio capture: %@", error.localizedDescription)
            )
        }

        resources.setAudioEngine(engine)
        self.recordingStartedUptime = ProcessInfo.processInfo.systemUptime
        self.isStartingRecording = false
        self.isRecording = true
        startElapsedTimer(for: sessionId)
        return true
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
        lastTranscribedScope = nil
        captureBuffer.reset()
        lastError = nil
    }

    // MARK: - Dual Transcription Pipeline (Live SFSpeechRecognizer + Host Whisper RPC)

    public func stopAndTranscribe(
        store: OrbitMacAppStore,
        language: String? = nil
    ) async -> OrbitMacVoiceTranscriptionResult? {
        let boundScope = capturedRecordingScope ?? Self.currentScope(for: store)
        let captured = stopRecording()
        lastTranscribedScope = boundScope
        guard matchesActiveScope(boundScope, in: store) else {
            return nil
        }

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

        let hostId = boundScope.hostId
        let agentId = boundScope.agentId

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
                guard matchesActiveScope(boundScope, in: store) else {
                    return nil
                }
                if let data = rawJson.data(using: .utf8) {
                    let result = try JSONDecoder().decode(OrbitMacVoiceTranscriptionResult.self, from: data)
                    let trimmedHostText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedHostText.isEmpty || result.parsedIntent != nil {
                        return result
                    }
                    // Host returned `system_client_fallback` with empty text -> parse local transcript on host.
                    if hasLocalTranscript {
                        let parsed = await parseTranscriptWithHostOrLocalFallback(
                            desktop: desktop,
                            hostId: hostId,
                            agentId: agentId,
                            transcript: captured.localTranscript,
                            language: effectiveLanguage,
                            durationMs: captured.durationMs
                        )
                        guard matchesActiveScope(boundScope, in: store) else { return nil }
                        return parsed
                    }
                }
            } catch {
                guard matchesActiveScope(boundScope, in: store) else {
                    return nil
                }
                // If host STT failed, seamlessly degrade to on-device SFSpeechRecognizer
                // transcript when captured; otherwise surface the real host error to the user!
                if hasLocalTranscript {
                    let parsed = await parseTranscriptWithHostOrLocalFallback(
                        desktop: desktop,
                        hostId: hostId,
                        agentId: agentId,
                        transcript: captured.localTranscript,
                        language: effectiveLanguage,
                        durationMs: captured.durationMs
                    )
                    guard matchesActiveScope(boundScope, in: store) else { return nil }
                    return parsed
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
                let parsed = await parseTranscriptWithHostOrLocalFallback(
                    desktop: desktop,
                    hostId: hostId,
                    agentId: agentId,
                    transcript: captured.localTranscript,
                    language: effectiveLanguage,
                    durationMs: captured.durationMs
                )
                guard matchesActiveScope(boundScope, in: store) else { return nil }
                return parsed
            }
            guard matchesActiveScope(boundScope, in: store) else { return nil }
            return OrbitMacVoiceTranscriptionResult(
                text: captured.localTranscript,
                language: effectiveLanguage,
                durationMs: UInt64(max(0, captured.durationMs)),
                backendUsed: "apple_speech",
                parsedIntent: nil,
                approvalSafety: nil
            )
        }

        guard matchesActiveScope(boundScope, in: store) else { return nil }
        let msg = OrbitL10n.tr("No speech detected")
        lastError = msg
        store.showToast(msg, style: .info)
        return nil
    }

    /// Executes a daemon-parsed voice intent or appends transcribed text cleanly into the Composer.
    /// Verifies that the active `(hostId, agentId, draftKey)` still matches the bound recording scope
    /// before injecting/submitting text or executing `approvePermission` / `denyPermission`.
    public func executeTranscriptionResult(
        _ result: OrbitMacVoiceTranscriptionResult,
        store: OrbitMacAppStore,
        expectedScope: RecordingScope? = nil,
        onAppendText: (String) -> Void,
        onSubmitPrompt: (_ steerOverride: Bool?) -> Void
    ) async {
        let boundScope = expectedScope ?? lastTranscribedScope
        if let boundScope, !matchesActiveScope(boundScope, in: store) {
            return
        }

        let hostId = boundScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.activeComposerHostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        let agentId = boundScope?.agentId ?? store.activeScope?.agentId

        guard let intent = result.parsedIntent else {
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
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
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty else {
                store.showToast(OrbitL10n.tr("No speech detected"), style: .info)
                return
            }
            let currentBlank = !store.composer.hasNonWhitespaceText
            let explicitSend = currentBlank
                && spoken.lowercased() != result.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            onAppendText(spoken)
            if explicitSend {
                onSubmitPrompt(nil)
            }

        case let .switchAgent(query):
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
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
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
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
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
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
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            let trimmedRequestId = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRequestId.isEmpty,
                  let hostId,
                  let agentId,
                  store.activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: agentId) else {
                return
            }
            let scopedStageStore = store.stagePool.existingStore(
                for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            )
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
            guard !pendingAllowedDecisions.isEmpty || (scopedStageStore?.pendingPermissions.contains {
                if case let .permissionRequest(_, reqId, _, _, _, _, _, _, _, _, _) = $0 {
                    return reqId == trimmedRequestId
                }
                return false
            } == true) else {
                return
            }
            let denyToken = OrbitMacAppStore.resolveWireDenyDecision(from: pendingAllowedDecisions) ?? "deny"
            store.resolvePermission(requestId: trimmedRequestId, decision: denyToken)
            store.showToast(OrbitL10n.tr("Permission denied by voice"), style: .info)

        case .cancel:
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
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

    // MARK: - Private Helpers

    private func matchesActiveScope(_ expected: RecordingScope, in store: OrbitMacAppStore) -> Bool {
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
