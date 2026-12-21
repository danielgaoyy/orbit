import AVFoundation
import Foundation
import os
import Speech

// MARK: - Lock-Protected Real-Time Audio Capture Buffer (16kHz Mono PCM16LE + RMS Meter)

final class OrbitMacVoiceAudioCaptureBuffer: @unchecked Sendable {
    static let targetSampleRate: Double = 16_000
    /// Cap buffered recording at 180 seconds (~5.76 MB) to bound peak RAM cleanly.
    private static let maxPcmBytes: Int = 16_000 * 180 * 2
    /// Pre-allocated scratch frame capacity for multi-channel downmix (avoids CoreAudio render-thread allocs).
    private static let initialMultiChannelScratchFrames: Int = 4_096

    private struct Storage {
        var pcm16LeBytes: [UInt8] = []
        var phaseRemainder: Double = 0
        var lastLevelDispatchUptime: TimeInterval = 0
        var smoothedLevel: Double = 0
    }

    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())
    /// Dedicated pre-allocated downmix scratch buffer for multi-channel microphones (`channelCount > 1`).
    private let scratchLock = OSAllocatedUnfairLock<[Float]>(initialState: [])

    /// Resets capture state. Pass `preallocate: true` right before starting `AVAudioEngine` so
    /// `pcm16LeBytes` (capped at `maxPcmBytes`) and the multi-channel scratch buffer are reserved
    /// off the real-time CoreAudio thread and never reallocate inside the lock while recording.
    func reset(preallocate: Bool = false) {
        lock.withLock { state in
            state.pcm16LeBytes.removeAll(keepingCapacity: preallocate)
            if preallocate && state.pcm16LeBytes.capacity < Self.maxPcmBytes {
                state.pcm16LeBytes.reserveCapacity(Self.maxPcmBytes)
            }
            state.phaseRemainder = 0
            state.lastLevelDispatchUptime = 0
            state.smoothedLevel = 0
        }
        scratchLock.withLock { scratch in
            if preallocate {
                if scratch.count < Self.initialMultiChannelScratchFrames {
                    scratch = [Float](repeating: 0, count: Self.initialMultiChannelScratchFrames)
                }
            } else {
                scratch.removeAll(keepingCapacity: false)
            }
        }
    }

    /// Processes a CoreAudio render-thread buffer: computes perceptual RMS audio level (`0...1`)
    /// and resamples to 16kHz mono PCM16LE with zero heap allocations on steady-state mono/multi-channel
    /// capture. Returns a throttled level update (~30Hz) when due.
    func ingest(buffer: AVAudioPCMBuffer) -> CGFloat? {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let inputRate = buffer.format.sampleRate
        guard frameCount > 0, channelCount > 0, inputRate > 0,
              let channelData = buffer.floatChannelData else {
            return nil
        }

        let step = inputRate / Self.targetSampleRate
        let now = ProcessInfo.processInfo.systemUptime

        if channelCount == 1 {
            // Mono fast-path: read `channelData[0]` directly with zero heap allocations.
            let ch0 = channelData[0]
            var sumSquares: Double = 0
            for i in 0..<frameCount {
                let sample = ch0[i]
                sumSquares += Double(sample * sample)
            }
            let rms = sqrt(sumSquares / Double(frameCount))
            let instantLevel = min(1.0, max(0.0, pow(min(1.0, rms * 7.5), 0.65)))

            return lock.withLock { state in
                Self.resampleIntoPcm(
                    state: &state,
                    frameCount: frameCount,
                    step: step
                ) { idx in
                    ch0[idx]
                }
                return Self.updateSmoothedLevel(state: &state, instantLevel: instantLevel, now: now)
            }
        }

        // Multi-channel path: reuse pre-allocated scratch buffer without allocating on steady-state callbacks.
        return scratchLock.withLock { scratch in
            if scratch.count < frameCount {
                scratch = [Float](repeating: 0, count: frameCount)
            }
            let invChannels = 1.0 / Float(channelCount)
            var sumSquares: Double = 0
            for i in 0..<frameCount {
                var acc: Float = 0
                for ch in 0..<channelCount {
                    acc += channelData[ch][i]
                }
                let sample = acc * invChannels
                scratch[i] = sample
                sumSquares += Double(sample * sample)
            }
            let rms = sqrt(sumSquares / Double(frameCount))
            let instantLevel = min(1.0, max(0.0, pow(min(1.0, rms * 7.5), 0.65)))

            return lock.withLock { state in
                Self.resampleIntoPcm(
                    state: &state,
                    frameCount: frameCount,
                    step: step
                ) { idx in
                    scratch[idx]
                }
                return Self.updateSmoothedLevel(state: &state, instantLevel: instantLevel, now: now)
            }
        }
    }

    private static func resampleIntoPcm(
        state: inout Storage,
        frameCount: Int,
        step: Double,
        sampleAt: (Int) -> Float
    ) {
        guard state.pcm16LeBytes.count < maxPcmBytes else { return }
        var pos = state.phaseRemainder
        let limit = Double(frameCount)
        while pos < limit && state.pcm16LeBytes.count + 2 <= maxPcmBytes {
            let idx0 = Int(pos)
            let frac = Float(pos - Double(idx0))
            let s0 = sampleAt(idx0)
            let s1 = (idx0 + 1 < frameCount) ? sampleAt(idx0 + 1) : s0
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

    private static func updateSmoothedLevel(
        state: inout Storage,
        instantLevel: Double,
        now: TimeInterval
    ) -> CGFloat? {
        // Smooth attack/release for calm native waveform bars, throttled to ~30Hz.
        let alpha = instantLevel > state.smoothedLevel ? 0.55 : 0.25
        state.smoothedLevel = state.smoothedLevel + (instantLevel - state.smoothedLevel) * alpha
        guard now - state.lastLevelDispatchUptime >= 0.033 else {
            return nil
        }
        state.lastLevelDispatchUptime = now
        return CGFloat(state.smoothedLevel)
    }

    func drainPcm16LeData() -> Data {
        let data = lock.withLock { state -> Data in
            let drained = Data(state.pcm16LeBytes)
            state.pcm16LeBytes.removeAll(keepingCapacity: false)
            state.phaseRemainder = 0
            state.smoothedLevel = 0
            return drained
        }
        scratchLock.withLock { scratch in
            scratch.removeAll(keepingCapacity: false)
        }
        return data
    }
}

// MARK: - Playback Delegate Proxy (`AVSpeechSynthesizerDelegate` + `AVAudioPlayerDelegate`)

final class OrbitMacVoicePlaybackDelegate: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate, @unchecked Sendable {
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

final class OrbitMacVoiceResourcesBox: @unchecked Sendable {
    private final class Storage: @unchecked Sendable {
        var audioEngine: AVAudioEngine?
        var audioConfigObserver: NSObjectProtocol?
        var speechRecognizer: SFSpeechRecognizer?
        var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
        var recognitionTask: SFSpeechRecognitionTask?
        var elapsedTimerTask: Task<Void, Never>?
        var activePlaybackGeneration: UInt64 = 0
        var activeUtterance: AVSpeechUtterance?
        var utteranceGeneration: UInt64 = 0
        var audioPlayer: AVAudioPlayer?
        var playerGeneration: UInt64 = 0
        /// Lazily instantiated on the first `speakUtterance(_:generation:)` call so users who never
        /// invoke TTS avoid eager SpeechSynthesis daemon initialization during Composer mount.
        var speechSynthesizer: AVSpeechSynthesizer?
        let playbackDelegate = OrbitMacVoicePlaybackDelegate()
    }

    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    func configurePlayback(onGenerationFinished: @escaping @MainActor @Sendable (UInt64) -> Void) {
        lock.withLock { state in
            state.playbackDelegate.setCallbacks(
                onSynthesizerEnded: { [weak self] synthesizer, utterance in
                    guard let self else { return }
                    let matchedGen: UInt64? = self.lock.withLock { inner in
                        guard let activeSynth = inner.speechSynthesizer,
                              synthesizer === activeSynth,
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
            state.speechSynthesizer?.delegate = state.playbackDelegate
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

    func setAudioEngine(
        _ engine: AVAudioEngine?,
        onConfigurationChange: (@Sendable () -> Void)? = nil
    ) {
        let newObserver: NSObjectProtocol? = {
            guard let engine, let onConfigurationChange else { return nil }
            return NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in
                onConfigurationChange()
            }
        }()

        let previous: (engine: AVAudioEngine?, observer: NSObjectProtocol?) = lock.withLock { state in
            let oldEngine = state.audioEngine
            let oldObserver = state.audioConfigObserver
            state.audioEngine = engine
            state.audioConfigObserver = newObserver
            return ((oldEngine !== engine) ? oldEngine : nil, oldObserver)
        }
        if let oldObserver = previous.observer {
            NotificationCenter.default.removeObserver(oldObserver)
        }
        if let previousEngine = previous.engine {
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
            let synth: AVSpeechSynthesizer
            if let existing = state.speechSynthesizer {
                synth = existing
            } else {
                let created = AVSpeechSynthesizer()
                created.delegate = state.playbackDelegate
                state.speechSynthesizer = created
                synth = created
            }
            return (oldPlayer, synth)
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
            observer: NSObjectProtocol?,
            engine: AVAudioEngine?,
            request: SFSpeechAudioBufferRecognitionRequest?,
            task: SFSpeechRecognitionTask?
        ) = lock.withLock { state in
            let tuple = (
                state.elapsedTimerTask,
                state.audioConfigObserver,
                state.audioEngine,
                state.recognitionRequest,
                state.recognitionTask
            )
            state.elapsedTimerTask = nil
            state.audioConfigObserver = nil
            state.audioEngine = nil
            state.recognitionRequest = nil
            state.recognitionTask = nil
            state.speechRecognizer = nil
            return tuple
        }

        extracted.timer?.cancel()
        if let observer = extracted.observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let engine = extracted.engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        extracted.request?.endAudio()
        extracted.task?.cancel()
    }

    func stopPlayback(generation: UInt64) {
        let extracted: (player: AVAudioPlayer?, synth: AVSpeechSynthesizer?) = lock.withLock { state in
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
        if let synth = extracted.synth, synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
    }

    /// Thread-safe full teardown invoked from `OrbitMacVoiceDictationController.deinit`
    /// without `isolated deinit` or `unsafe` pointers.
    func teardownAll() {
        let extracted: (
            timer: Task<Void, Never>?,
            observer: NSObjectProtocol?,
            engine: AVAudioEngine?,
            request: SFSpeechAudioBufferRecognitionRequest?,
            task: SFSpeechRecognitionTask?,
            player: AVAudioPlayer?,
            synth: AVSpeechSynthesizer?
        ) = lock.withLock { state in
            let tuple = (
                state.elapsedTimerTask,
                state.audioConfigObserver,
                state.audioEngine,
                state.recognitionRequest,
                state.recognitionTask,
                state.audioPlayer,
                state.speechSynthesizer
            )
            state.elapsedTimerTask = nil
            state.audioConfigObserver = nil
            state.audioEngine = nil
            state.recognitionRequest = nil
            state.recognitionTask = nil
            state.speechRecognizer = nil
            state.activePlaybackGeneration &+= 1
            state.activeUtterance = nil
            state.utteranceGeneration = 0
            state.audioPlayer = nil
            state.playerGeneration = 0
            state.speechSynthesizer = nil
            state.playbackDelegate.setCallbacks(onSynthesizerEnded: nil, onAudioPlayerEnded: nil)
            return tuple
        }

        extracted.timer?.cancel()
        if let observer = extracted.observer {
            NotificationCenter.default.removeObserver(observer)
        }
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
        if let synth = extracted.synth {
            synth.delegate = nil
            synth.stopSpeaking(at: .immediate)
        }
    }
}
