import AVFoundation
import Foundation
import Observation
import os

// MARK: - Voice Settings Wire DTOs, Catalog Helpers & Thread-Safe TTS Preview Player

struct OrbitVoiceWireConfig: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var stt_backend: String = "local_whisper"
    var tts_backend: String = "system_native"
    var language: String? = nil
    var vad_threshold: Double = 0.012
    var preroll_ms: Int = 300
    var silence_hangover_ms: Int = 750
    var auto_speak_responses: Bool = false
    var voice_id: String? = nil
    var openai_endpoint_url: String? = nil
    var openai_api_key_env: String? = nil
    var stt_model_id: String = "whisper-base-q5"
    var tts_model_id: String = "kokoro-82m-q8"

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        stt_backend = try c.decodeIfPresent(String.self, forKey: .stt_backend) ?? "local_whisper"
        tts_backend = try c.decodeIfPresent(String.self, forKey: .tts_backend) ?? "system_native"
        language = try c.decodeIfPresent(String.self, forKey: .language)
        vad_threshold = try c.decodeIfPresent(Double.self, forKey: .vad_threshold) ?? 0.012
        preroll_ms = try c.decodeIfPresent(Int.self, forKey: .preroll_ms) ?? 300
        silence_hangover_ms = try c.decodeIfPresent(Int.self, forKey: .silence_hangover_ms) ?? 750
        auto_speak_responses = try c.decodeIfPresent(Bool.self, forKey: .auto_speak_responses) ?? false
        voice_id = try c.decodeIfPresent(String.self, forKey: .voice_id)
        openai_endpoint_url = try c.decodeIfPresent(String.self, forKey: .openai_endpoint_url)
        openai_api_key_env = try c.decodeIfPresent(String.self, forKey: .openai_api_key_env)
        stt_model_id = try c.decodeIfPresent(String.self, forKey: .stt_model_id) ?? "whisper-base-q5"
        tts_model_id = try c.decodeIfPresent(String.self, forKey: .tts_model_id) ?? "kokoro-82m-q8"
    }
}

struct OrbitVoiceModelDescriptor: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let name: String
    let size_bytes: UInt64
    let installed: Bool
}

struct OrbitVoiceWireState: Decodable, Equatable, Sendable {
    let config: OrbitVoiceWireConfig
    let models: [OrbitVoiceModelDescriptor]?
}

struct OrbitSystemVoiceOption: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let language: String
}

enum OrbitVoiceModelCatalog {
    static let kokoroPresetVoices: [(id: String, label: String)] = [
        ("af_heart", "af_heart (American Female · Default)"),
        ("af_bella", "af_bella (American Female)"),
        ("af_sarah", "af_sarah (American Female)"),
        ("am_adam", "am_adam (American Male)"),
        ("am_michael", "am_michael (American Male)"),
        ("bf_emma", "bf_emma (British Female)"),
        ("zf_xiaobei", "zf_xiaobei (Mandarin Female)"),
        ("jf_alpha", "jf_alpha (Japanese Female)"),
    ]

    static func canonicalSttModelId(for backend: String) -> String? {
        switch backend {
        case "local_whisper": return "whisper-base-q5"
        case "local_sense_voice": return "sensevoice-small-int8"
        default: return nil
        }
    }

    static func modelMatchesSttBackend(_ model: OrbitVoiceModelDescriptor, backend: String) -> Bool {
        guard model.kind.lowercased() == "stt" else { return false }
        let lowerId = model.id.lowercased()
        switch backend {
        case "local_whisper":
            return lowerId.contains("whisper")
        case "local_sense_voice":
            return lowerId.contains("sensevoice") || lowerId.contains("sense_voice")
        default:
            return false
        }
    }
}

private struct UncheckedMediaRef<Value>: @unchecked Sendable {
    let value: Value
}

private final class OrbitSettingsTtsPlaybackBox: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var synthesizer: AVSpeechSynthesizer?
        var audioPlayer: AVAudioPlayer?
        var synthesisTask: Task<Void, Never>?
        var generation: UInt64 = 0
        var onFinished: (@MainActor () -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    nonisolated func configure(onFinished: @escaping @MainActor () -> Void) {
        lock.withLock { state in
            state.onFinished = onFinished
        }
    }

    nonisolated func beginSynthesisGeneration() -> UInt64 {
        let result = lock.withLock { state -> (UInt64, Task<Void, Never>?) in
            state.generation &+= 1
            let old = state.synthesisTask
            state.synthesisTask = nil
            return (state.generation, old)
        }
        result.1?.cancel()
        return result.0
    }

    nonisolated func installSynthesisTask(_ task: Task<Void, Never>, forGeneration generation: UInt64) {
        let stale = lock.withLock { state -> Bool in
            guard state.generation == generation else { return true }
            state.synthesisTask = task
            return false
        }
        if stale {
            task.cancel()
        }
    }

    nonisolated func clearSynthesisTask(ifGeneration generation: UInt64) {
        lock.withLock { state in
            if state.generation == generation {
                state.synthesisTask = nil
            }
        }
    }

    nonisolated func isCurrentGeneration(_ generation: UInt64) -> Bool {
        lock.withLock { $0.generation == generation }
    }

    nonisolated func speakUtterance(_ utterance: AVSpeechUtterance) {
        stopPlaybackOnly()
        let synthRef = lock.withLock { state -> UncheckedMediaRef<AVSpeechSynthesizer> in
            if let existing = state.synthesizer {
                return UncheckedMediaRef(value: existing)
            }
            let created = AVSpeechSynthesizer()
            created.delegate = self
            state.synthesizer = created
            return UncheckedMediaRef(value: created)
        }
        synthRef.value.speak(utterance)
    }

    nonisolated func playAudio(_ player: AVAudioPlayer) -> Bool {
        stopPlaybackOnly()
        player.delegate = self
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

    nonisolated func stopAll() {
        let snapshot = lock.withLock { state -> UncheckedMediaRef<(Task<Void, Never>?, AVSpeechSynthesizer?, AVAudioPlayer?)> in
            state.generation &+= 1
            let t = state.synthesisTask
            let s = state.synthesizer
            let p = state.audioPlayer
            state.synthesisTask = nil
            state.audioPlayer = nil
            return UncheckedMediaRef(value: (t, s, p))
        }
        let (task, synth, player) = snapshot.value
        task?.cancel()
        if let player {
            player.delegate = nil
            player.stop()
        }
        if let synth, synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
    }

    nonisolated private func stopPlaybackOnly() {
        let snapshot = lock.withLock { state -> UncheckedMediaRef<(AVSpeechSynthesizer?, AVAudioPlayer?)> in
            let s = state.synthesizer
            let p = state.audioPlayer
            state.audioPlayer = nil
            return UncheckedMediaRef(value: (s, p))
        }
        let (synth, player) = snapshot.value
        if let player {
            player.delegate = nil
            player.stop()
        }
        if let synth, synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
    }

    nonisolated func teardown() {
        let snapshot = lock.withLock { state -> UncheckedMediaRef<(Task<Void, Never>?, AVSpeechSynthesizer?, AVAudioPlayer?)> in
            state.generation &+= 1
            let t = state.synthesisTask
            let s = state.synthesizer
            let p = state.audioPlayer
            state.synthesisTask = nil
            state.synthesizer = nil
            state.audioPlayer = nil
            state.onFinished = nil
            return UncheckedMediaRef(value: (t, s, p))
        }
        let (task, synth, player) = snapshot.value
        task?.cancel()
        if let player {
            player.delegate = nil
            player.stop()
        }
        if let synth {
            synth.delegate = nil
            if synth.isSpeaking {
                synth.stopSpeaking(at: .immediate)
            }
        }
    }

    deinit {
        teardown()
    }

    nonisolated private func notifyFinishedIfIdle() {
        let callback: (@MainActor () -> Void)? = lock.withLock { state in
            let synthBusy = state.synthesizer?.isSpeaking ?? false
            let playerBusy = state.audioPlayer?.isPlaying ?? false
            guard !synthBusy, !playerBusy else { return nil }
            return state.onFinished
        }
        if let callback {
            Task { @MainActor in callback() }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        notifyFinishedIfIdle()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        notifyFinishedIfIdle()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        lock.withLock { state in
            if state.audioPlayer === player {
                state.audioPlayer = nil
            }
        }
        notifyFinishedIfIdle()
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        lock.withLock { state in
            if state.audioPlayer === player {
                state.audioPlayer = nil
            }
        }
        notifyFinishedIfIdle()
    }
}

@MainActor
@Observable
final class OrbitSettingsTtsPreviewPlayer {
    private(set) var isSpeaking: Bool = false

    @ObservationIgnored
    private let box = OrbitSettingsTtsPlaybackBox()

    init() {
        box.configure { [weak self] in
            self?.isSpeaking = false
        }
    }

    deinit {
        box.teardown()
    }

    func stop() {
        box.stopAll()
        isSpeaking = false
    }

    func preview(
        text: String,
        ttsBackend: String,
        language: String?,
        voiceId: String?,
        hostId: String?,
        desktop: OrbitDesktopCore?
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()

        let trimmedVoiceId = voiceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVoiceId = (trimmedVoiceId?.isEmpty == false) ? trimmedVoiceId : nil
        let effectiveLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)

        if ttsBackend != "system_native", let desktop, let hostId {
            isSpeaking = true
            let generation = box.beginSynthesisGeneration()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.box.clearSynthesisTask(ifGeneration: generation) }
                do {
                    let wavBytes: Data? = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        let rawJson = try desktop.synthesizeVoiceSpeechJson(
                            hostId: hostId,
                            text: trimmed,
                            language: effectiveLanguage,
                            voiceId: effectiveVoiceId
                        )
                        guard let data = rawJson.data(using: .utf8) else { return nil }
                        let speech = try JSONDecoder().decode(OrbitMacVoiceSpeechResult.self, from: data)
                        return Data(base64Encoded: speech.audioWavBase64)
                    }
                    guard !Task.isCancelled, self.box.isCurrentGeneration(generation) else { return }
                    if let wavBytes, !wavBytes.isEmpty,
                       let player = try? AVAudioPlayer(data: wavBytes),
                       self.box.playAudio(player) {
                        self.isSpeaking = true
                        return
                    }
                } catch {
                    guard !Task.isCancelled, self.box.isCurrentGeneration(generation) else { return }
                }
                guard !Task.isCancelled, self.box.isCurrentGeneration(generation) else { return }
                self.speakNative(trimmed, language: effectiveLanguage, voiceId: effectiveVoiceId)
            }
            box.installSynthesisTask(task, forGeneration: generation)
            return
        }

        speakNative(trimmed, language: effectiveLanguage, voiceId: effectiveVoiceId)
    }

    private func speakNative(_ text: String, language: String?, voiceId: String?) {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceId, let matched = AVSpeechSynthesisVoice(identifier: voiceId) {
            utterance.voice = matched
        } else if let language, !language.isEmpty {
            utterance.voice = AVSpeechSynthesisVoice(language: language)
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        isSpeaking = true
        box.speakUtterance(utterance)
    }
}
